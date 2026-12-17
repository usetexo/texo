import AppKit
import Combine
import TexoCore
import Foundation
import SwiftUI

///
/// ```sh
/// TEXO_SHOT=/tmp/agentpane.png TEXO_PROBE=agentshot app/.build/debug/Context
/// TEXO_COMPOSER_SHOT=1 TEXO_SHOT_WIDTH=360 TEXO_PROBE=agentshot app/.build/debug/Context
/// ```
///
enum AgentPaneProbe {
    private final class StateWindow: NSWindow {
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    }

    @MainActor
    static func asyncUserInputCheck() -> Bool {
        let model = AgentStreamModel(probeSessionID: "async-user-input")
        defer { model.detach() }
        func feed(_ model: AgentStreamModel, _ kind: String, _ seq: Int, _ fields: [String: Any] = [:]) {
            var object = fields; object["type"] = kind; object["seq"] = seq
            model.ingestForProbe(String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self))
        }
        func question(_ id: String, _ text: String, options: [String] = []) -> [String: Any] {
            ["request_id":id, "call_id":id, "delivery":"async", "questions":[
                ["id":"q0", "header":"上线方式", "question":text,
                 "options":options.map { ["label":$0, "description":""] }, "multi_select":false]]]
        }
        feed(model, "session_started", 1, ["agent":"codex", "protocol_version":1, "capabilities":["user_input", "steer", "cancel"]])
        feed(model, "configuration_applied", 2)
        feed(model, "turn_started", 3)
        feed(model, "assistant_message", 4, ["item":"intro", "text":"两个修复已在同一分支中，我会继续核对 worker 的处理范围。"])
        feed(model, "user_input_required", 5, question("one", "你希望如何分开上线？", options:["严格分开版本：先部署仅含心跳修复的补丁", "按服务分批：先更新心跳 worker，再更新其他 worker 和 API"]))
        feed(model, "user_input_required", 6, question("two", "还有补充要求吗？"))
        var ok = model.pendingUserInput?.id == "one" && model.asyncUserInputs.count == 2
            && model.showsLiveActivity && model.canAcceptPrompt && model.messages.compactMap(\.tool).isEmpty
        ok = snapshot(model, defaultPath:"/tmp/texo-async-user-input.png") && ok
        feed(model, "turn_completed", 7)
        ok = ok && !model.busy && model.pendingUserInput?.id == "one" && model.canAcceptPrompt
        let restored = AgentStreamModel(probeSessionID: "async-user-input-restored")
        defer { restored.detach() }
        if let cached = try? model.cachedPanelForProbe() { try? restored.restorePanelForProbe(cached) }
        ok = ok && restored.asyncUserInputs == model.asyncUserInputs && restored.pendingUserInput?.questions.first?.options.count == 2
        var sent: [[String:Any]] = []
        model.captureTerminalInputForProbe { sent.append($0) }
        model.answer(["q0":"按服务分批"], requestID:"one")
        ok = ok && model.pendingUserInput?.id == "two" && sent.count == 1 && sent[0]["request_id"] as? String == "one"
            && sent[0]["answers"] as? [String:String] == ["q0":"按服务分批"]
        model.answer(nil, requestID:"one") // stale card callbacks cannot submit the next question
        ok = ok && sent.count == 1
        model.answer(nil, requestID:"two")
        ok = ok && sent.count == 2 && model.pendingUserInput == nil && sent[1]["cancel"] as? Bool == true
        // A failed delivery reopens only its own request; resolved older events do not revive it.
        feed(model, "user_input_required", 8, question("one", "重试问题"))
        feed(model, "user_input_resolved", 10, ["request_id":"one", "delivery":"async"])
        feed(model, "user_input_required", 9, question("one", "迟到的旧问题"))
        ok = ok && model.pendingUserInput == nil
        feed(model, "user_input_required", 11, question("new", "保留跨轮次的问题"))
        feed(model, "user_input_required", 12, ["request_id":"blocking", "call_id":"blocking", "questions":[]])
        feed(model, "turn_cancelled", 13)
        ok = ok && model.pendingUserInput?.id == "new"
        feed(model, "session_started", 14, ["agent":"codex", "protocol_version":1])
        ok = ok && model.pendingUserInput == nil
        // The broker can send a pending question from before the selected history page.
        let q = question("snapshot", "历史页以外的问题")
        var stateQuestion = q; stateQuestion["type"] = "user_input_required"; stateQuestion["seq"] = 2
        feed(restored, "panel_snapshot", 0, ["version":1, "epoch":"fixture", "sequence":20,
            "events":[["type":"turn_completed", "seq":20]],
            "state":[["type":"session_started", "seq":1, "agent":"codex"], stateQuestion, ["type":"turn_completed", "seq":20]]])
        ok = ok && restored.pendingUserInput?.id == "snapshot" && !restored.busy
        print(ok ? "✓ 异步问卷：选项、自由填写、队列、跨轮次、缓存、快照、重试与迟到事件" : "✗ 异步问卷状态不完整")
        return ok
    }

    @MainActor
    static func composerSelectionCheck() -> Bool {
        var ok = true
        for agent in ["codex", "claude", "opencode", "texo-agent"] {
            let model = AgentStreamModel(probeSessionID: "composer-selection-\(agent)")
            let timing = agent == "texo-agent" ? "permission_mode_live" : "permission_mode_next_turn"
            let modes: [[String: String]] = agent == "opencode"
                ? [["id":"build", "name":"build"], ["id":"plan", "name":"plan"], ["id":"review", "name":"review"]]
                : [["id":"auto", "name":"自动"], ["id":"plan", "name":"计划"]]
            for event: [String: Any] in [
                ["type":"session_started", "seq":1, "agent":agent, "protocol_version":1, "cwd":"/workspace",
                 "capabilities":["model_select", "model_select_next_turn", "effort_select_next_turn", "permission_mode", timing, "steer"] + (agent == "opencode" ? ["session_mode"] : [])],
                ["type":"configuration_applied", "seq":2],
                ["type":"model_catalog", "seq":3, "models":[["id":"fixture", "name":"Example model", "efforts":["low", "high"]]]],
                ["type":"permission_modes", "seq":4, "modes":modes],
                ["type":"model_selected", "seq":5, "model":"fixture", "effort":"high"],
                ["type":"permission_mode_selected", "seq":6, "mode":agent == "opencode" ? "build" : "auto"],
                ["type":"turn_started", "seq":7],
                ["type":"model_selection_error", "seq":10, "message":"模型选择未生效"],
                ["type":"permission_mode_error", "seq":11, "message":"权限选择未生效"],
                // A successful selection can arrive behind its newer error on reconnect.
                ["type":"model_selected", "seq":8, "model":"fixture", "effort":"low"],
                ["type":"permission_mode_selected", "seq":9, "mode":"plan"],
            ] {
                if let data = try? JSONSerialization.data(withJSONObject: event), let line = String(data: data, encoding: .utf8) { model.ingestForProbe(line) }
            }
            var pass = model.busy && model.selectedEffort == "low" && model.selectedPermissionMode == "plan"
                && model.pendingApproval == nil && model.messages.filter { $0.role == .error }.count == 2
                && model.panelCapabilities.timing(for: .model) == .nextTurn
            if agent == "opencode" {
                let restored = AgentStreamModel(probeSessionID: "composer-mode-restored")
                defer { restored.detach() }
                if let cache = try? model.cachedPanelForProbe() { try? restored.restorePanelForProbe(cache) }
                pass = pass && model.modeSelectionLabel == "plan"
                    && model.permissionModes.count == 3 && model.selectionHelp(.permission) == L10n.tr("Connect to switch %@", L10n.tr("Mode"))
                    && model.panelCapabilities.timing(for: .permission) == .nextTurn
                    && restored.modeSelectionLabel == model.modeSelectionLabel
                    && restored.permissionModes == model.permissionModes
            }
            print(pass ? "✓ \(agent)：选择错误不终止轮次，迟到的有效选择仍可恢复" : "✗ \(agent)：输入栏状态不一致")
            ok = pass && snapshot(model, defaultPath: "/tmp/texo-composer-\(agent).png") && ok
            model.detach()
        }
        // Verify persistent pending indicator and clearing on completion/pending=false.
        let pendingProbe = AgentStreamModel(probeSessionID: "composer-selection-pending")
        for event: [String: Any] in [
            ["type":"session_started", "seq":1, "agent":"opencode", "protocol_version":1, "cwd":"/workspace",
             "capabilities":["model_select", "model_select_next_turn", "effort_select_next_turn", "permission_mode", "permission_mode_next_turn", "session_mode"]],
            ["type":"configuration_applied", "seq":2],
            ["type":"model_catalog", "seq":3, "models":[["id":"a", "name":"A", "efforts":["low", "high"]], ["id":"b", "name":"B", "efforts":["low", "high"]]]],
            ["type":"permission_modes", "seq":4, "modes":[["id":"build", "name":"build"], ["id":"plan", "name":"plan"]]],
            ["type":"model_selected", "seq":5, "model":"a", "effort":"low"],
            ["type":"permission_mode_selected", "seq":6, "mode":"build"],
            ["type":"turn_started", "seq":7],
            ["type":"model_selected", "seq":8, "model":"b", "effort":"high", "pending":true],
            ["type":"permission_mode_selected", "seq":9, "mode":"plan", "pending":true],
        ] {
            if let data = try? JSONSerialization.data(withJSONObject: event), let line = String(data: data, encoding: .utf8) { pendingProbe.ingestForProbe(line) }
        }
        let pendingLabels = [L10n.tr("Model"), L10n.tr("Reasoning Effort"), L10n.tr("Mode")].joined(separator: "、")
        let hasPending = pendingProbe.busy
            && pendingProbe.isSelectionPending(.model)
            && pendingProbe.isSelectionPending(.effort)
            && pendingProbe.isSelectionPending(.permission)
            && pendingProbe.pendingSelectionsSummary == L10n.tr("%@ changed. Changes take effect after this turn.", pendingLabels)
        for event: [String: Any] in [
            ["type":"turn_cancelled", "seq":10],
            ["type":"model_selected", "seq":11, "model":"b", "effort":"high"],
            ["type":"permission_mode_selected", "seq":12, "mode":"plan"],
        ] {
            if let data = try? JSONSerialization.data(withJSONObject: event), let line = String(data: data, encoding: .utf8) { pendingProbe.ingestForProbe(line) }
        }
        let cleared = !pendingProbe.busy && pendingProbe.pendingSelectionControls.isEmpty && pendingProbe.pendingSelectionsSummary == nil
        print(hasPending && cleared ? "✓ 待生效选择持续提示并在取消/应用后清除" : "✗ 待生效选择状态异常")
        pendingProbe.detach()
        return ok && hasPending && cleared
    }

    /// Exercise texo agent capabilities and, optionally, a transcript captured from
    /// the real Rust runtime against the deterministic local model fixture.
    @MainActor
    static func ctxAgentCheck() -> Bool {
        let metadataPass = ctxConfigurationMetadataCheck()
        let model = AgentStreamModel(probeSessionID: "texo-agent-contract")
        defer { model.detach() }
        if let path = ProcessInfo.processInfo.environment["TEXO_AGENT_EVENTS"],
           let log = try? String(contentsOfFile: path, encoding: .utf8) {
            for line in log.split(separator: "\n") { model.ingestForProbe(String(line)) }
            let pass = model.agentName == "texo-agent" && model.supportsSteer && model.supportsImages
                && model.supportsFiles && model.supportsModelSelect && model.supportsUserInput
                && model.configurationReady && !model.busy && model.pendingApproval == nil
                && model.pendingUserInput == nil
                && model.messages.contains { $0.role == .assistant && $0.text == "native acceptance complete" }
                && model.messages.contains { $0.role == .notice && $0.text.contains("Inspect code") }
                && model.usage.context?.used == 24
                && model.messages.compactMap(\.tool).count == 3
            print(pass ? "✓ texo agent 真实事件：能力、计划、问答、审批、用量及最终回复" : "✗ texo agent 真实事件状态不完整")
            return snapshot(model, defaultPath: "/tmp/texo-agent-panel.png") && pass && metadataPass
        }
        model.ingestForProbe(#"{"type":"session_started","seq":1,"agent":"texo-agent","cwd":"/w","capabilities":["prompt","cancel","steer","images","files","model_select","user_input","permission_mode"]}"#)
        model.ingestForProbe(#"{"type":"configuration_applied","seq":2,"model":"configured-model"}"#)
        model.ingestForProbe(#"{"type":"notice","seq":3,"message":"[in_progress] Inspect code"}"#)
        model.ingestForProbe(#"{"type":"turn_started","seq":4}"#)
        model.ingestForProbe(#"{"type":"tasks_updated","seq":5,"tasks":[{"id":"task-fixture","state":"waiting","prompt":"Review code","last_message":"","pending":{"type":"approval_required","approval_id":"approval-fixture","summary":"write_file safe.txt"}}]}"#)
        model.ingestForProbe(#"{"type":"tasks_updated","seq":4,"tasks":[]}"#)
        let pass = model.agentName == "texo-agent" && model.supportsSteer && model.canAcceptPrompt
            && model.supportsImages && model.supportsFiles && model.supportsModelSelect
            && model.backgroundTasks.count == 1
            && model.backgroundTasks.first?.requestID == "approval-fixture"
            && model.messages.contains { $0.role == .notice && $0.text.contains("Inspect code") }
        print(pass ? "✓ texo agent 能力与通知契约" : "✗ texo agent 能力与通知契约")
        let config = AgentStreamModel(probeSessionID: "texo-config-contract", agentRemote: "core")
        defer { config.detach() }
        config.ingestForProbe(#"{"type":"session_started","seq":1,"agent":"texo-agent","capabilities":["configure_model"]}"#)
        config.ingestForProbe(#"{"type":"configuration_required","seq":2,"ui_configuration":true,"provider":"opencode-go","has_key":false,"config_path":"/home/demo/.config/texo-agent/config.json"}"#)
        let missing = config.ctxAgentConfiguration?.baseURL == "https://opencode.ai/zen/go/v1" && !config.configurationReady
        config.ingestForProbe(#"{"type":"configuration_applied","seq":3,"ui_configuration":true,"provider":"opencode-go","base_url":"https://opencode.ai/zen/go/v1","model":"kimi-k2.6","has_key":true,"api_key":"should-never-cache"}"#)
        config.ingestForProbe(#"{"type":"configuration_required","seq":2,"ui_configuration":true,"provider":"anthropic"}"#)
        var restored = false
        if let data = try? config.cachedPanelForProbe() {
            let replay = AgentStreamModel(probeSessionID: "texo-config-restored")
            defer { replay.detach() }
            try? replay.restorePanelForProbe(data)
            restored = replay.ctxAgentConfiguration == config.ctxAgentConfiguration
                && !String(decoding: data, as: UTF8.self).contains("should-never-cache")
        }
        config.ingestForProbe(#"{"type":"turn_started","seq":4}"#)
        config.ingestForProbe(#"{"type":"configuration_error","seq":5,"ready":true,"message":"任务中不能改配置"}"#)
        let configPass = missing && restored && config.busy && config.configurationReady
            && config.ctxAgentConfiguration?.provider == "opencode-go"
        print(configPass ? "✓ texo agent 配置：首次初始化、过期回放、无 key 缓存、任务态保护" : "✗ texo agent 配置状态有误")
        if let path = ProcessInfo.processInfo.environment["TEXO_CONFIG_SHOT"] {
            let hosting = NSHostingView(rootView: CtxAgentConfigurationView(model: config).preferredColorScheme(.dark))
            hosting.frame = NSRect(x: 0, y: 0, width: 578, height: 460)
            let window = ProbeSupport.OffscreenWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = hosting
            hosting.layoutSubtreeIfNeeded()
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.2))
            if let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
                hosting.cacheDisplay(in: hosting.bounds, to: rep)
                if let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: path))
                    print("✓ texo agent 配置表单离屏渲染：\(path)")
                }
            }
        }
        let editor = CtxAgentSettingsEditor()
        editor.loaded = true
        editor.changeProvider("opencode-go")
        let publicFetch = editor.canFetch && !editor.canSave
        editor.models = ["kimi-k2.6", "minimax-m2.5"]
        editor.model = "minimax-m2.5"
        editor.apiKey = "fixture-only"
        let selectable = editor.canSave && editor.draft.model == "minimax-m2.5"
        editor.changeProvider("anthropic")
        let isolated = editor.models.isEmpty && editor.model.isEmpty && editor.apiKey.isEmpty && !editor.canFetch
        editor.changeProvider("kimi-code")
        let kimiDefaults = editor.baseURL == "https://api.kimi.com/coding/v1" && editor.model == "kimi-for-coding"
            && !editor.canSave && !editor.canFetch && editor.apiKey.isEmpty
        editor.apiKey = "kimi-fixture-only"
        let kimiReady = editor.canSave && editor.canFetch && editor.draft.provider == "kimi-code"
        let form = CtxAgentConfigurationViewModel(configuration: nil)
        form.provider = "kimi-code"
        let kimiFormDefaults = form.baseURL == editor.baseURL && form.modelID == editor.model && !form.valid
        form.apiKey = "kimi-fixture-only"
        let kimiPass = kimiDefaults && kimiReady && kimiFormDefaults && form.valid
        print(kimiPass ? "✓ Kimi Coding Plan 设置与会话表单：独立 Key、官方地址与默认模型" : "✗ Kimi Coding Plan 配置状态有误")
        let settingsPass = publicFetch && selectable && isolated && kimiPass && SettingsPage.texoAgent.matches("texo agent")
        print(settingsPass ? "✓ texo agent 全局设置：Go 公开目录、模型选择、服务切换清理、搜索入口" : "✗ texo agent 全局设置状态有误")
        if let path = ProcessInfo.processInfo.environment["TEXO_SETTINGS_SHOT"] {
            editor.changeProvider(ProcessInfo.processInfo.environment["TEXO_SETTINGS_SHOT_PROVIDER"] ?? "opencode-go")
            editor.models = editor.provider == "kimi-code" ? ["kimi-for-coding", "k3"] : ["kimi-k2.6", "minimax-m2.5"]
            editor.model = editor.provider == "kimi-code" ? "kimi-for-coding" : "minimax-m2.5"
            editor.catalogStatus = "已获取 2 个模型。请选择账号可用的模型。"
            let part = CtxAgentSettingsPart(model: WorkspaceModel(), editor: editor)
            let hosting = ToolPageView(insets: NSEdgeInsets(top: 30, left: 30, bottom: 30, right: 30))
            hosting.setContent([part.view])
            hosting.appearance = NSAppearance(named: .darkAqua)
            hosting.frame = NSRect(x: 0, y: 0, width: 680, height: editor.provider == "kimi-code" ? 780 : 520)
            let window = ProbeSupport.OffscreenWindow(contentRect: hosting.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = hosting
            window.makeKeyAndOrderFront(nil)
            hosting.layoutSubtreeIfNeeded()
            ProbeSupport.settle(0.5)
            if let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
                hosting.cacheDisplay(in: hosting.bounds, to: rep)
                if let png = rep.representation(using: .png, properties: [:]) { try? png.write(to: URL(fileURLWithPath: path)) }
            }
            window.orderOut(nil)
        }
        let experience = AgentStreamModel(probeSessionID: "texo-experience")
        defer { experience.detach() }
        for line in [
            #"{"type":"session_started","seq":1,"agent":"texo-agent","cwd":"/workspace","capabilities":["model_select","refresh_models","permission_mode","steer"]}"#,
            #"{"type":"configuration_applied","seq":2,"model":"kimi-k2.6"}"#,
            #"{"type":"model_catalog","seq":3,"models":[{"id":"kimi-k2.6","name":"kimi-k2.6"}],"loading":false}"#,
            #"{"type":"permission_modes","seq":4,"modes":[{"id":"default","name":"默认"},{"id":"auto","name":"自动"}]}"#,
            #"{"type":"permission_mode_selected","seq":5,"mode":"auto"}"#,
            #"{"type":"user_message","seq":6,"text":"整理今日的热门 AI 新闻"}"#,
            #"{"type":"turn_started","seq":7}"#,
            #"{"type":"tool_requested","seq":8,"call_id":"search","name":"web_search","arguments":{"query":"今日 AI 新闻"},"summary":"今日 AI 新闻"}"#,
            #"{"type":"tool_completed","seq":9,"call_id":"search","success":true,"output":"sources"}"#,
            #"{"type":"assistant_delta","seq":10,"item":"empty","text":" "}"#,
            #"{"type":"tool_requested","seq":11,"call_id":"command","name":"shell","summary":"{\"command\":\"ls -la\",\"timeout_seconds\":30}"}"#,
            #"{"type":"tool_started","seq":12,"call_id":"command","name":"shell"}"#,
            #"{"type":"rate_limit","seq":13,"replace":true,"supported":true,"loading":false,"plan":"OpenCode Go","checked_at":1791546000,"windows":[{"id":"go/rolling","label":"滚动额度","utilization":0.25,"resets_at":"2026-10-09T18:00:00.000Z"},{"id":"go/weekly","label":"每周额度","utilization":0.4,"resets_at":"2026-10-12T00:00:00.000Z"},{"id":"go/monthly","label":"每月额度","utilization":0.6,"resets_at":"2026-11-01T00:00:00.000Z"}]}"#
        ] { experience.ingestForProbe(line) }
        experience.ingestForProbe(#"{"type":"model_selected","seq":14,"model":"kimi-k2.6"}"#)
        let groups = experience.snapshots.compactMap { if case .tools(let value) = $0.kind { return value }; return nil }
        let experiencePass = groups.count == 1 && groups.first?.current == L10n.tr("Running") + " ls -la"
            && groups.first?.headline.contains(L10n.tr("Web searches: %lld", 1)) == true
            && experience.selectedPermissionMode == "auto" && experience.usage.windows.count == 3
        print(experiencePass ? "✓ texo 体验：空回复不分组、旧 JSON 摘要、联网搜索、Auto 与 Go 额度" : "✗ texo 体验回归失败")
        if let directory = ProcessInfo.processInfo.environment["TEXO_EXPERIENCE_SHOTS"] {
            func render<V: View>(_ view: V, name: String, size: NSSize) {
                let hosting = NSHostingView(rootView: view.frame(width: size.width, height: size.height).background(AppTheme.canvas).preferredColorScheme(.dark))
                hosting.frame = NSRect(origin: .zero, size: size)
                let window = ProbeSupport.OffscreenWindow(contentRect: hosting.frame, styleMask: [.titled], backing: .buffered, defer: false)
                window.contentView = hosting; window.makeKeyAndOrderFront(nil)
                hosting.layoutSubtreeIfNeeded(); ProbeSupport.settle(0.3)
                if let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
                    hosting.cacheDisplay(in: hosting.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name))
                }
                window.orderOut(nil)
            }
            render(AgentStreamView(model: experience), name: "panel.png", size: NSSize(width: 800, height: 540))
            render(AgentUsagePopover(usage: experience.usage, style: .current, refresh: {}), name: "usage.png", size: NSSize(width: 300, height: 310))
            render(CtxAgentLogsView(sessionID: "fixture", remote: nil), name: "logs.png", size: NSSize(width: 610, height: 350))
        }
        return pass && configPass && settingsPass && experiencePass && metadataPass
    }

    @MainActor
    private static func ctxConfigurationMetadataCheck() -> Bool {
        var ok = true
        func check(_ name: String, _ condition: Bool) {
            print(condition ? "PASS \(name)" : "FAIL \(name)")
            ok = ok && condition
        }
        let fields = ["providers", "permission_review", "global_permission_review", "default_permission_review"]
        // Test each field independently: null is normal on the wire; malformed
        // scalars and collections should also leave optional metadata absent.
        for field in fields {
            for value: Any in [NSNull(), "invalid", 42, true, [NSNull()], ["model": 42]] {
                let info = CtxAgentConfigurationInfo(event: [field: value])
                check("texo configuration ignores invalid \(field): \(value)",
                      info.providers == nil && info.permissionReview == nil
                      && info.globalPermissionReview == nil && info.defaultPermissionReview == nil)
                check("texo configuration capability follows field presence",
                      info.supportsGlobalPermissionReview == (field == "default_permission_review"))
            }
        }
        let legacy = CtxAgentConfigurationInfo(event: [:])
        check("texo legacy metadata remains optional", legacy.providers == nil && legacy.permissionReview == nil
              && legacy.globalPermissionReview == nil && legacy.defaultPermissionReview == nil
              && legacy.supportsGlobalPermissionReview == false)
        let review: [String: Any] = ["provider":"opencode-go", "base_url":"https://opencode.ai/zen/go/v1",
            "model":"deepseek-v4.1-flash", "filter_tokens":2048, "review_tokens":2048, "timeout_seconds":20]
        let valid = CtxAgentConfigurationInfo(event: ["providers":[["provider":"kimi-code", "model":"kimi-for-coding",
            "base_url":"https://api.kimi.com/coding/v1", "has_key":true, "permission_review":NSNull()]],
            "permission_review":review, "global_permission_review":review, "default_permission_review":review])
        check("texo configuration decodes valid providers and all review settings",
              valid.providers?.first?.provider == "kimi-code" && valid.permissionReview?.model == "deepseek-v4.1-flash"
              && valid.globalPermissionReview == valid.permissionReview && valid.defaultPermissionReview == valid.permissionReview)

        let started = #"{"type":"session_started","seq":1,"agent":"texo-agent","capabilities":["configure_model"]}"#
        let required = #"{"type":"configuration_required","seq":2,"ui_configuration":true,"provider":"opencode-go","providers":null,"permission_review":null,"global_permission_review":null,"default_permission_review":null}"#
        let applied = #"{"type":"configuration_applied","seq":3,"ui_configuration":true,"provider":"opencode-go","model":"kimi-k2.6","has_key":true,"providers":[],"permission_review":{"filter_tokens":2048,"review_tokens":2048,"timeout_seconds":20},"global_permission_review":null,"default_permission_review":{"provider":"opencode-go","base_url":"https://opencode.ai/zen/go/v1","model":"deepseek-v4.1-flash","filter_tokens":2048,"review_tokens":2048,"timeout_seconds":20}}"#
        let model = AgentStreamModel(probeSessionID: "texo-null-configuration")
        let replay = AgentStreamModel(probeSessionID: "texo-null-configuration-replay")
        let cached = AgentStreamModel(probeSessionID: "texo-null-configuration-cache")
        defer { model.detach(); replay.detach(); cached.detach() }
        model.ingestForProbe(started)
        model.ingestForProbe(required)
        check("texo fresh unconfigured session accepts null settings", !model.configurationReady
              && model.ctxAgentConfiguration?.provider == "opencode-go"
              && model.ctxAgentConfiguration?.supportsGlobalPermissionReview == true)
        model.ingestForProbe(applied)
        check("texo configured session retains inherited review default", model.configurationReady
              && model.ctxAgentConfiguration?.globalPermissionReview == nil
              && model.ctxAgentConfiguration?.defaultPermissionReview?.model == "deepseek-v4.1-flash")
        replay.ingestForProbe("{\"type\":\"panel_snapshot\",\"version\":1,\"epoch\":\"null-settings\",\"sequence\":3,\"events\":[],\"state\":[\(started),\(required),\(applied)]}")
        check("texo reconnect snapshot accepts null settings", replay.configurationReady
              && replay.ctxAgentConfiguration == model.ctxAgentConfiguration)
        if let data = try? replay.cachedPanelForProbe() {
            try? cached.restorePanelForProbe(data)
            check("texo cached metadata retains inherited review default", cached.configurationReady
                  && cached.ctxAgentConfiguration == model.ctxAgentConfiguration)
        } else { check("texo null configuration cache encodes", false) }
        return ok
    }

    /// All runtimes share Claude's collapsed thoughts and monotonic live state.
    @MainActor
    static func progressCheck() -> Bool {
        var passed = true
        for agent in ["claude", "codex", "opencode", "deepseek", "texo-agent", "antigravity"] {
            let model = AgentStreamModel(probeSessionID: "progress-" + agent)
            defer { model.detach() }
            func feed(_ kind: String, _ seq: Int, _ fields: [String: Any] = [:]) {
                var value = fields; value["type"] = kind; value["seq"] = seq
                model.ingestForProbe(String(decoding: try! JSONSerialization.data(withJSONObject: value), as: UTF8.self))
            }
            feed("session_started", 1, ["agent":agent,"capabilities":["prompt", "cancel"]])
            feed("configuration_applied", 2, ["model":"fixture"])
            feed("user_message", 3, ["text":"检查项目，完成修改并验证结果"])
            feed("turn_started", 4, ["timestamp_ms":Date().addingTimeInterval(-321).timeIntervalSince1970 * 1000])
            feed("reasoning_delta", 6, ["item":"think", "text":"先检查项目中的实现，"])
            feed("reasoning_delta", 7, ["item":"think", "text":"再验证修改结果。"])
            let thinking = model.messages.filter { $0.role == .reasoning }
            passed = passed && thinking.count == 1 && thinking[0].text == "先检查项目中的实现，再验证修改结果。"
                && model.activityLabel == "正在思考…" && model.turnStartedAt != nil
                && !(model.expandedReasoning[thinking[0].id] ?? false)
            if let directory = ProcessInfo.processInfo.environment["TEXO_PROGRESS_SHOTS"] {
                passed = snapshot(model, defaultPath: directory + "/" + agent + "-thinking.png") && passed
            }
            feed("model_activity", 8, ["phase":"retrying", "next_attempt":2])
            passed = passed && model.activityLabel.contains("第 2 次")
            let cached = try? model.cachedPanelForProbe()
            let restored = AgentStreamModel(probeSessionID: "progress-cache-" + agent)
            defer { restored.detach() }
            if let cached { try? restored.restorePanelForProbe(cached) }
            passed = passed && restored.activityLabel == model.activityLabel && restored.turnStartedAt == model.turnStartedAt
            feed("turn_cancelled", 10)
            feed("model_activity", 5, ["phase":"reasoning"])
            feed("reasoning_delta", 9, ["item":"old", "text":"迟到的旧事件"])
            passed = passed && !model.busy && model.activity == nil
            feed("turn_started", 11)
            passed = passed && model.turnStartedAt == nil && model.activityLabel == "等待模型响应…"
            feed("assistant_delta", 12, ["item":"empty", "text":""])
            passed = passed && !model.messages.contains { $0.role == .assistant }
            feed("assistant_delta", 13, ["item":"reply", "text":"完成"])
            passed = passed && model.activityLabel == "正在回复…"
            feed("turn_failed", 15, ["message":"fixture failure"])
            feed("model_activity", 14, ["phase":"retrying", "next_attempt":3])
            passed = passed && !model.busy && model.activity == nil
            feed("turn_started", 16)
            feed("turn_completed", 17)
            passed = passed && !model.busy && model.activity == nil && !model.showsLiveActivity

            // A slow earlier command stays active while four newer commands finish.
            // The old all-history tool check hid the only indicator at the bottom.
            feed("turn_started", 18, ["timestamp_ms":Date().addingTimeInterval(-45).timeIntervalSince1970 * 1000])
            feed("tool_requested", 19, ["call_id":"background", "name":"shell", "summary":"slow-command"])
            feed("tool_started", 20, ["call_id":"background"])
            passed = passed && model.showsLiveActivity
            feed("assistant_message", 21, ["item":"progress", "text":"后台命令还在执行，我继续核对其他结果。"])
            for index in 0..<4 {
                feed("tool_requested", 22 + index * 2, ["call_id":"check-\(index)", "name":"shell", "summary":"check-\(index)"])
                feed("tool_completed", 23 + index * 2, ["call_id":"check-\(index)", "success":true])
            }
            let groups = model.snapshots.compactMap { if case .tools(let group) = $0.kind { return group }; return nil }
            passed = passed && groups.first?.active == true && groups.last?.active == false
                && groups.last?.headline == "跑了 4 条命令" && model.showsLiveActivity
            if let directory = ProcessInfo.processInfo.environment["TEXO_PROGRESS_SHOTS"], agent == "codex" {
                passed = snapshot(model, defaultPath: directory + "/background-tool.png") && passed
            }
            if let cached = try? model.cachedPanelForProbe() {
                try? restored.restorePanelForProbe(cached)
                passed = passed && restored.showsLiveActivity && restored.turnStartedAt == model.turnStartedAt
            } else { passed = false }
            feed("tool_completed", 30, ["call_id":"background", "success":true])
            passed = passed && model.showsLiveActivity
            feed("approval_required", 31, ["approval_id":"approval", "call_id":"approval-tool", "name":"shell"])
            passed = passed && !model.showsLiveActivity
            feed("approval_resolved", 32, ["approval_id":"approval", "call_id":"approval-tool", "decision":"deny"])
            passed = passed && model.showsLiveActivity
            feed("user_input_required", 33, ["request_id":"question", "call_id":"question-tool", "questions":[]])
            passed = passed && !model.showsLiveActivity
            feed("user_input_resolved", 34, ["request_id":"question", "call_id":"question-tool"])
            passed = passed && model.showsLiveActivity
            feed("turn_completed", 35)
            passed = passed && !model.showsLiveActivity
            feed("turn_started", 36)
            feed("turn_cancelled", 37)
            passed = passed && !model.showsLiveActivity
            feed("turn_started", 38)
            feed("turn_failed", 39, ["message":"fixture failure"])
            passed = passed && !model.showsLiveActivity
            feed("turn_started", 40)
            feed("turn_completed", 41, ["background":true])
            let backgroundVisible = !model.busy && model.showsLiveActivity
                && model.activityLabel == "后台任务仍在运行…" && model.turnStartedAt == nil
            if !backgroundVisible { print("✗ \(agent) 后台活动：busy=\(model.busy) live=\(model.showsLiveActivity) label=\(model.activityLabel)") }
            passed = passed && backgroundVisible
            if let cached = try? model.cachedPanelForProbe() {
                try? restored.restorePanelForProbe(cached)
                let restoredVisible = restored.showsLiveActivity && restored.activityLabel == model.activityLabel
                if !restoredVisible { print("✗ \(agent) 缓存后台活动：live=\(restored.showsLiveActivity) label=\(restored.activityLabel)") }
                passed = passed && restoredVisible
            } else { passed = false }
            feed("background_cleared", 43)
            feed("turn_started", 42)
            let backgroundCleared = !model.showsLiveActivity && model.activity == nil
            if !backgroundCleared { print("✗ \(agent) 清除后台活动：live=\(model.showsLiveActivity) phase=\(String(describing: model.activity))") }
            passed = passed && backgroundCleared

            feed("turn_started", 44)
            let authorityLive = model.busy && model.showsLiveActivity
            model.syncAuthority(isBusy: true)
            let authorityKept = model.busy && model.showsLiveActivity
            model.syncAuthority(isBusy: false)
            let authoritySettled = !model.busy && !model.showsLiveActivity && !model.messages.isEmpty
            if !(authorityLive && authorityKept && authoritySettled) {
                print("✗ \(agent) 权威状态收口：live=\(authorityLive) kept=\(authorityKept) settled=\(authoritySettled)")
            }
            passed = passed && authorityLive && authorityKept && authoritySettled
            // A late idle inventory update can clear the panel before the next
            // busy inventory arrives; no new turn_started follows between tools.
            model.syncAuthority(isBusy: true)
            let authorityRestored = model.busy && model.showsLiveActivity
            feed("turn_completed", 45)
            passed = passed && authorityRestored && !model.showsLiveActivity
            if agent == "antigravity" {
                feed("tool_requested", 46, ["call_id":"ask", "name":"Run ask_question"])
                feed("user_input_required", 47, ["source":"antigravity", "request_id":"original-question", "call_id":"ask", "name":"Run ask_question",
                    "questions":[["id":"q0", "question":"选择哪款游戏？", "options":[["label":"匣中百兵"], ["label":"星骰秘典"]], "multi_select":false]]])
                passed = passed && !model.showsLiveActivity && model.pendingUserInput?.questions.first?.options.count == 2
                    && model.snapshots.contains { if case .tools(let g) = $0.kind { return g.current?.hasPrefix("等你回答：") == true }; return false }
                if let directory = ProcessInfo.processInfo.environment["TEXO_PROGRESS_SHOTS"] {
                    passed = snapshot(model, defaultPath: directory + "/antigravity-question.png") && passed
                }
                var sent: [[String: Any]] = []
                model.captureTerminalInputForProbe { sent.append($0) }
                passed = model.answer(["q0":"星骰秘典"], requestID:"original-question") && passed
                passed = passed && sent.count == 1 && sent[0]["request_id"] as? String == "original-question"
                feed("user_input_resolved", 48, ["request_id":"original-question", "call_id":"ask"])
                feed("tool_completed", 49, ["call_id":"ask", "success":true])
                feed("turn_started", 50)
                passed = passed && model.busy && model.showsLiveActivity && model.pendingUserInput == nil
            }
        }
        print(passed ? "✓ Claude / Codex / OpenCode / DeepSeek / texo agent：折叠思考、重试、缓存、乱序回放、后台工具进度及停止状态一致" : "✗ 统一思考面板回归失败")
        return passed
    }

    /// Prepend real history into the real transcript, including a concurrent live row.
    @MainActor
    static func historyScrollCheck() -> Bool {
        let root = ProbeSupport.claimProbeRoot("historyscroll")
        defer { ProbeSupport.releaseProbeRoot(root) }
        // An unavailable isolated target makes navigation-triggered requests observable:
        // programmatic movement must stay silent, while user navigation reports failure.
        let model = AgentStreamModel(sessionID: "historyscroll", hostIdentity: "probe-historyscroll",
            target: .viaBroker(socket: root.appendingPathComponent("unavailable.sock").path, session: "historyscroll"))
        func page(_ type: String, _ range: Range<Int>, before: Int?) {
            let events: [[String: Any]] = range.map { i in
                ["type": i % 2 == 0 ? "user_message" : "assistant_message", "seq": i,
                 "item": "m\(i)", "text": String(repeating: "第 \(i) 条消息，保留正在阅读的位置。", count: i % 4 + 1)]
            }
            let object: [String: Any] = ["type": type, "version": 1, "epoch": "scroll",
                "sequence": 1000, "before": before.map { $0 as Any } ?? NSNull(), "events": events, "state": []]
            model.ingestForProbe(String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self))
        }
        page("panel_snapshot", 100..<130, before: 100)
        let layout = AgentTranscriptLayout()
        let window = ProbeSupport.OffscreenWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 860, height: 620),
            styleMask: [.titled], backing: .buffered, defer: false)
        defer { window.orderOut(nil); model.detach() }
        let view = NSHostingView(rootView: AgentStreamView(model: model, layout: layout))
        window.contentView = view
        window.makeKeyAndOrderFront(nil)
        ProbeSupport.settle(0.7)
        guard let scroll = TranscriptHistoryLoadProbe.findScroll(in: view) else { return false }
        let ticket = model.historyPrependTicket
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 180))
        scroll.reflectScrolledClipView(scroll.contentView)
        ProbeSupport.settle(0.05)
        var ok = !model.historyLoading && model.historyError == nil && model.historyBefore == 100
        print("\(ok ? "PASS" : "FAIL") programmatic movement keeps history unchanged")
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 120))
        scroll.reflectScrolledClipView(scroll.contentView)
        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
        TranscriptScrollProbe.userScroll(scroll, to: 0)
        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
        let automatic = ProbeSupport.waitFor(timeout: 2) { model.historyError != nil }
            && !model.historyLoading && model.historyBefore == 100
            && model.historyPrependTicket == ticket && model.messages.count == 30
        print("\(automatic ? "PASS" : "FAIL") upward navigation requests history without losing messages or cursor on failure")
        ok = automatic && ok
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        model.loadEarlier()
        let requested = model.historyError != nil && !model.historyLoading
            && model.historyBefore == 100 && model.messages.count == 30 && model.scrollOffset != nil
        print("\(requested ? "PASS" : "FAIL") explicit history load reports failure without losing the cursor or reading position")
        ok = ok && requested
        model.loadEarlier()
        let retried = model.historyError != nil && !model.historyLoading && model.historyBefore == 100
        print("\(retried ? "PASS" : "FAIL") failed history load can be requested again")
        ok = ok && retried
        for (range, before, y) in [(80..<100, Optional(80), CGFloat(120)), (60..<80, nil, CGFloat(0))] {
            TranscriptScrollProbe.userScroll(scroll, to: y)
            model.park(at: y)
            ProbeSupport.settle(0.15)
            let ticket = model.historyPrependTicket
            let count = model.messages.count
            NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
            func finishPage() {
                NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
                ProbeSupport.settle(0.08)
                let deferred = model.historyPrependTicket == ticket && model.messages.count == count
                    && model.historyLoading && model.scrollSession.machine.historyState == .waitingForIdle
                print("\(deferred ? "PASS" : "FAIL") history arrival keeps the live scrolling document unchanged")
                ok = deferred && ok
                NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
            }
            if let text = scroll.documentView as? NSTextView {
                guard let layout = text.textLayoutManager, let content = layout.textContentManager,
                      let viewport = layout.textViewportLayoutController.viewportRange else { return false }
                let index = content.offset(from: content.documentRange.location, to: viewport.location)
                let string = text.string as NSString
                let needle = string.substring(with: NSRange(location: index, length: min(12, string.length - index)))
                func position() -> CGFloat {
                    let match = (text.string as NSString).range(of: needle)
                    guard match.location != NSNotFound,
                          let y = TranscriptTextView.Keeper.historyCharacterY(match.location, in: text) else { return .infinity }
                    return y - scroll.contentView.bounds.minY
                }
                let initial = position()
                page("panel_history", range, before: before)
                finishPage()
                ProbeSupport.settle(0.6)
                let after = position()
                let pass = abs(initial - after) < 2 && !model.historyLoading
                    && model.scrollSession.machine.historyState == (before == nil ? .exhausted : .ready)
                print("\(pass ? "PASS" : "FAIL") TextKit prepend anchor: \(initial) -> \(after)")
                ok = ok && pass
                continue
            }
            let candidates = model.rows.compactMap { row -> (UInt64, CGFloat)? in
                layout.history.viewportOffset(for: row.id).map { (row.id, $0) }
            }
            guard let anchor = candidates.filter({ $0.1 <= 0 }).max(by: { $0.1 < $1.1 })
                ?? candidates.min(by: { $0.1 < $1.1 }) else { print("FAIL no history anchor"); return false }
            page("panel_history", range, before: before)
            finishPage()
            // Same wheel gesture reaches the edge without moving the clip.
            // It must not cancel the anchor captured by the history page.
            NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
            model.ingestForProbe(#"{"type":"assistant_message","seq":1001,"item":"live","text":"实时更新不能抢走历史位置"}"#)
            ProbeSupport.settle(0.6)
            let after = layout.history.viewportOffset(for: anchor.0) ?? .infinity
            let pass = abs(after - anchor.1) < 2 && !layout.history.isRestoring && !model.historyLoading
                && model.scrollSession.machine.historyState == (before == nil ? .exhausted : .ready)
            print("\(pass ? "PASS" : "FAIL") prepend anchor \(anchor.0): \(anchor.1) -> \(after)")
            ok = pass && ok
        }
        return ok && model.historyBefore == nil
    }

    @MainActor
    static func syncCheck() -> Bool {
        let model = AgentStreamModel(probeSessionID: "sync-contract")
        let snapshot = #"{"type":"panel_snapshot","version":1,"epoch":"e","sequence":10,"before":2,"events":[{"seq":2,"type":"user_message","text":"question"},{"seq":3,"type":"assistant_message","item":"a","text":"first","streaming":true}],"state":[{"seq":1,"type":"session_started","agent":"codex"},{"seq":4,"type":"model_selected","model":"new-model"},{"seq":5,"type":"turn_started"},{"seq":6,"type":"approval_required","approval_id":"p","call_id":"t","name":"shell","summary":"run"}]}"#
        model.ingestForProbe(snapshot)
        guard model.messages.filter({ $0.role == .assistant }).map(\.text) == ["first"],
              model.busy, model.pendingApproval?.id == "p", model.selectedModel == "new-model" else {
            print("FAIL panel snapshot state"); return false
        }
        let delta = #"{"type":"panel_delta","version":1,"epoch":"e","sequence":11,"events":[{"seq":11,"type":"assistant_delta","item":"a","text":" second"}]}"#
        model.ingestForProbe(delta); model.ingestForProbe(delta)
        guard model.messages.filter({ $0.role == .assistant }).map(\.text) == ["first second"] else {
            print("FAIL duplicate resume"); return false
        }
        model.ingestForProbe(snapshot)
        guard model.messages.last?.text == "first second", model.busy,
              model.pendingApproval?.id == "p", model.selectedModel == "new-model" else {
            print("FAIL stale snapshot replaced current content or state"); return false
        }
        print("PASS stale snapshot preserves current content and state")
        func replica(_ sequence: UInt64, _ frames: [String], epoch: String = "e") -> Data {
            try! JSONSerialization.data(withJSONObject: ["epoch": epoch, "sequence": sequence,
                "lower": 0, "upper": sequence + 1, "frames": frames])
        }
        try! model.restoreReplicaForProbe(replica(10, [snapshot]))
        let olderEpoch = snapshot.replacingOccurrences(of: "\"epoch\":\"e\"", with: "\"epoch\":\"d\"")
            .replacingOccurrences(of: "\"sequence\":10", with: "\"sequence\":999")
        try! model.restoreReplicaForProbe(replica(999, [olderEpoch], epoch: "d"))
        guard model.messages.last?.text == "first second" else {
            print("FAIL older replica replaced a newer local projection"); return false
        }
        print("PASS older replica preserves the newer local projection")
        let staged = AgentStreamModel(probeSessionID: "replica-atomic")
        staged.ingestForProbe(snapshot.replacingOccurrences(of: "\"sequence\":10", with: "\"sequence\":20"))
        let replicaDelta = delta.replacingOccurrences(of: "11", with: "30")
        try! staged.restoreReplicaForProbe(replica(30, [snapshot, replicaDelta]))
        guard staged.messages.last?.text == "first second" else {
            print("FAIL newer replica lost its older base"); return false
        }
        try! staged.restoreReplicaForProbe(replica(40, [snapshot]))
        guard staged.messages.last?.text == "first second" else {
            print("FAIL incomplete replica changed the current projection"); return false
        }
        print("PASS replica installs its complete base and deltas atomically")
        let newEpoch = snapshot.replacingOccurrences(of: "\"epoch\":\"e\"", with: "\"epoch\":\"next\"")
        staged.ingestForProbe(newEpoch)
        guard staged.messages.last?.text == "first" else {
            print("FAIL new epoch could not reset its cursor"); return false
        }
        staged.detach()
        print("PASS a new epoch may restart its cursor")
        model.ingestForProbe(#"{"type":"panel_history","version":1,"epoch":"e","sequence":11,"before":null,"events":[{"seq":1,"type":"user_message","text":"old"},{"seq":0,"type":"turn_completed"}],"state":[]}"#)
        guard model.busy, model.pendingApproval?.id == "p", model.selectedModel == "new-model",
              model.messages.first?.text == "old", model.historyBefore == nil else {
            print("FAIL history changed current state"); return false
        }
        // A new snapshot discards expanded history and replaces the timeline.
        model.ingestForProbe(snapshot.replacingOccurrences(of: "\"sequence\":10", with: "\"sequence\":11"))
        guard model.messages.filter({ $0.role == .user }).map(\.text) == ["question"] else {
            print("FAIL snapshot replacement"); return false
        }
        model.scrollSession.send(.wheel)
        model.ingestForProbe(#"{"type":"panel_history","version":1,"epoch":"e","sequence":12,"before":null,"events":[{"seq":1,"type":"user_message","text":"deferred"}],"state":[]}"#)
        model.ingestForProbe(#"{"type":"panel_delta","version":1,"epoch":"e","sequence":12,"events":[{"seq":12,"type":"assistant_delta","item":"a","text":" live"}]}"#)
        guard model.messages.first?.text == "question", model.historyBefore == 2 else {
            print("FAIL future history applied during live scroll"); return false
        }
        model.scrollSession.send(.sample(unchanged: true))
        model.scrollSession.send(.sample(unchanged: true))
        ProbeSupport.settle(0.05)
        guard model.messages.first?.text == "deferred", model.historyBefore == nil,
              model.messages.last?.text == "first live" else {
            print("FAIL gesture end lost deferred history or live updates"); return false
        }
        print("PASS future history waits for both live sequence and gesture end")
        model.scrollSession.send(.wheel)
        model.ingestForProbe(#"{"type":"panel_history","version":1,"epoch":"e","sequence":12,"before":null,"events":[{"seq":0,"type":"user_message","text":"obsolete"}],"state":[]}"#)
        model.ingestForProbe(snapshot.replacingOccurrences(of: "\"sequence\":10", with: "\"sequence\":12"))
        model.scrollSession.send(.sample(unchanged: true))
        model.scrollSession.send(.sample(unchanged: true))
        ProbeSupport.settle(0.05)
        guard model.messages.first?.text == "question", model.historyBefore == 2 else {
            print("FAIL replacement snapshot retained deferred history"); return false
        }
        print("PASS replacement snapshot discards deferred history")
        model.detach()
        print("PASS panel snapshot, cursor resume, history isolation, replacement")
        return forkStateCheck()
    }

    @MainActor
    static func forkStateCheck() -> Bool {
        var ok = true
        func check(_ name: String, _ pass: Bool) {
            print(pass ? "PASS \(name)" : "FAIL \(name)"); ok = ok && pass
        }
        let history = #"[{"seq":1,"type":"session_started","agent":"codex"},{"seq":2,"type":"turn_started"},{"seq":3,"type":"assistant_delta","item":"a","text":"partial"},{"seq":4,"type":"tool_requested","call_id":"t","name":"shell"},{"seq":5,"type":"tool_started","call_id":"t"},{"seq":6,"type":"approval_required","approval_id":"p","call_id":"p","name":"shell"},{"seq":7,"type":"user_input_required","request_id":"q","call_id":"q","questions":[]}]"#
        let events = (try! JSONSerialization.jsonObject(with: Data(history.utf8))) as! [[String: Any]]
        let boundary = #"{"seq":10,"type":"session_started","agent":"codex"}"#
        let model = AgentStreamModel(probeSessionID: "fork-state")
        for event in events {
            model.ingestForProbe(String(decoding: try! JSONSerialization.data(withJSONObject: event), as: UTF8.self))
        }
        check("source is still active before fork boundary", model.busy && model.pendingApproval != nil && model.pendingUserInput != nil)
        // Simulate a cache written by the old client: it stored the new session
        // watermark but left the old turn, stream and prompts alive.
        var cache = try! JSONSerialization.jsonObject(with: model.cachedPanelForProbe()) as! [String: Any]
        var tracks = cache["stateSeqs"] as! [Any]
        if let index = tracks.firstIndex(where: { ($0 as? String) == "session" }) { tracks[index + 1] = 10 }
        cache["stateSeqs"] = tracks
        let restored = AgentStreamModel(probeSessionID: "fork-cache")
        try! restored.restorePanelForProbe(JSONSerialization.data(withJSONObject: cache))
        check("old cache settles inherited state", !restored.busy && restored.pendingApproval == nil && restored.pendingUserInput == nil)
        check("old cache settles inherited tools", restored.messages.compactMap(\.tool).allSatisfy { $0.phase == .interrupted })
        check("old cache stops streaming", (try! JSONSerialization.jsonObject(with: restored.cachedPanelForProbe()) as! [String: Any])["assistantID"] == nil)

        model.ingestForProbe(boundary)
        check("fork starts idle without inherited prompts", !model.busy && model.pendingApproval == nil && model.pendingUserInput == nil)
        check("fork tools are interrupted", model.messages.compactMap(\.tool).allSatisfy { $0.phase == .interrupted })
        let shot = AgentStreamModel(probeSessionID: "fork-shot")
        try! shot.restorePanelForProbe(model.cachedPanelForProbe())
        shot.ingestForProbe(#"{"seq":11,"type":"configuration_applied","model":"codex"}"#)
        for row in shot.snapshots {
            if case .tools(let group) = row.kind { shot.toggleGroup(group.key) }
        }
        check("fork state renders", snapshot(shot, defaultPath: "/tmp/texo-agent-fork-state.png"))
        model.ingestForProbe(#"{"seq":8,"type":"tool_requested","call_id":"late","name":"read"}"#)
        model.ingestForProbe(#"{"seq":9,"type":"tool_started","call_id":"late"}"#)
        check("late historical tools stay stopped", model.messages.last?.tool?.phase == .interrupted)
        model.ingestForProbe(#"{"seq":11,"type":"turn_started"}"#)
        model.ingestForProbe(#"{"seq":12,"type":"tool_requested","call_id":"new","name":"shell"}"#)
        model.ingestForProbe(#"{"seq":13,"type":"tool_started","call_id":"new"}"#)
        model.ingestForProbe(#"{"seq":14,"type":"approval_required","approval_id":"new-p","call_id":"new","name":"shell"}"#)
        model.ingestForProbe(#"{"seq":0,"type":"session_started","agent":"old"}"#)
        check("new turn keeps its activity", model.busy && model.pendingApproval?.id == "new-p" && model.messages.last?.tool?.phase == .waitingApproval)

        let delayed = AgentStreamModel(probeSessionID: "fork-delayed")
        delayed.ingestForProbe(#"{"seq":11,"type":"turn_started"}"#)
        delayed.ingestForProbe(#"{"seq":12,"type":"approval_required","approval_id":"live","call_id":"t","name":"shell"}"#)
        delayed.ingestForProbe(boundary)
        delayed.ingestForProbe(#"{"seq":2,"type":"turn_completed"}"#)
        delayed.ingestForProbe(#"{"seq":3,"type":"approval_required","approval_id":"old","call_id":"old","name":"shell"}"#)
        check("late session boundary preserves the newer turn and approval", delayed.busy && delayed.pendingApproval?.id == "live")

        let snapshot = AgentStreamModel(probeSessionID: "fork-snapshot")
        snapshot.ingestForProbe(#"{"type":"panel_snapshot","version":1,"epoch":"fork","sequence":10,"events":\#(history),"state":[{"seq":2,"type":"turn_started"},\#(boundary)]}"#)
        check("snapshot installs settled tools and turn", !snapshot.busy && snapshot.messages.compactMap(\.tool).allSatisfy { $0.phase == .interrupted })
        snapshot.ingestForProbe(#"{"type":"panel_history","version":1,"epoch":"fork","sequence":10,"events":[{"seq":8,"type":"tool_requested","call_id":"page","name":"shell"},{"seq":9,"type":"tool_started","call_id":"page"}]}"#)
        check("history pagination cannot revive old tools", snapshot.messages.last?.tool?.phase == .interrupted && !snapshot.busy)
        snapshot.ingestForProbe(#"{"type":"panel_delta","version":1,"epoch":"fork","sequence":12,"events":[{"seq":11,"type":"turn_started"},{"seq":12,"type":"tool_requested","call_id":"live","name":"shell"}]}"#)
        try! restored.restorePanelForProbe(snapshot.cachedPanelForProbe())
        check("cache round trip preserves the new turn", restored.busy && restored.messages.last?.tool?.phase == .requested)
        return ok
    }

    @MainActor
    static func textShot() -> Bool {
        let sample = "**DeepSeek 今日中午降价，缓存输入最高降 60%**\n\n9 月 10 日 12:00 起，Flash 系列空闲时段每百万 Token 的价格调整为：缓存命中输入 0.02 元、未命中输入 1 元、输出 4 元；高峰价格翻倍。对大量重复使用上下文的应用更有吸引力，输出价格降幅约为 11%。\n\n- 把 `limit_req_zone` 换成 `limit_conn_zone`，键用 `$binary_remote_addr`\n- cookie 门放在 map 里判断，没带 cookie 的先 302 去种一枚"
        let levels: [(String, CGFloat)] = [("0.96（T3 原值）", 0.96), ("0.90（app 通用）", 0.90), ("0.84", 0.84), ("0.78", 0.78)]
        let style = AgentPaneStyle.current
        let view = HStack(alignment: .top, spacing: 24) {
            ForEach(Array(levels.enumerated()), id: \.offset) { _, level in
                VStack(alignment: .leading, spacing: 10) {
                    Text(level.0).font(.system(size: 11)).foregroundStyle(Color(white: 0.55))
                    AgentMarkdownView(
                        text: sample, bodySize: style.bodySize, lineSpacing: style.lineSpacing,
                        blockSpacing: style.blockSpacing, itemSpacing: style.itemSpacing,
                        foreground: Color(white: level.1), strongWeight: style.strongWeight,
                        typeface: style.typeface, strongForeground: style.strongForeground
                    )
                }
                .frame(width: 300, alignment: .topLeading)
            }
        }
        .padding(24)
        .background(style.canvas)
        .preferredColorScheme(.dark)
        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(x: 0, y: 0, width: 1344, height: 420)
        let window = ProbeSupport.OffscreenWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        defer { window.orderOut(nil) }
        window.contentView = hosting
        window.orderFront(nil)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.5))
        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { print("✗ 画不出来"); return false }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else { print("✗ 编不出 PNG"); return false }
        let path = ProcessInfo.processInfo.environment["TEXO_SHOT"] ?? "/tmp/texo-agenttext.png"
        try? data.write(to: URL(fileURLWithPath: path))
        print("✓ 正文亮度四档画在 \(path)")
        return true
    }

    @MainActor
    static func shot() -> Bool {
        let model = AgentStreamModel(probeSessionID: "shot")
        let events: [String] = [
            #"{"type":"session_started","seq":1,"cwd":"/tmp/demo-workspace","capabilities":["prompt","images","model_select"]}"#,
            #"{"type":"model_catalog","seq":19,"models":[{"id":"gpt-6-astra","name":"GPT-6-Astra","description":"最强的那档","efforts":["low","medium","high","xhigh"],"default_effort":"medium","images":true,"is_default":true},{"id":"gpt-5.6-sol","name":"GPT-5.6-Sol","description":"日常够用","efforts":["low","medium","high"],"default_effort":"low","images":true,"is_default":false}]}"#,
            #"{"type":"model_selected","seq":20,"model":"gpt-6-astra","effort":"high"}"#,
            #"{"type":"configuration_applied","seq":2,"model":"gpt-6-astra"}"#,
            #"{"type":"user_message","seq":3,"text":"把 /watch 页的爬虫限流从按来源改成按并发，limit_conn 6，加一道 cookie 门。改完跑一遍 nginx -t。"}"#,
            #"{"type":"turn_started","seq":4,"model":"gpt-6-astra"}"#,
            #"{"type":"assistant_delta","seq":5,"text":"先看一下现在的限流配置，然后分三步改：\n\n- 把 `limit_req_zone` 换成 `limit_conn_zone`，键用 `$binary_remote_addr`\n- 在 `location /watch` 里加 `limit_conn watch 6`\n- cookie 门放在 `map` 里判断，没带 cookie 的先 302 去种一枚\n\n"}"#,
            #"{"type":"tool_requested","seq":6,"call_id":"c1","name":"shell","summary":"grep -n 'limit_' /etc/nginx/sites-enabled/demo.conf"}"#,
            #"{"type":"tool_started","seq":7,"call_id":"c1"}"#,
            #"{"type":"tool_completed","seq":8,"call_id":"c1","success":true,"output":"12:    limit_req_zone $binary_remote_addr zone=watch:10m rate=10r/s;\n48:        limit_req zone=watch burst=20 nodelay;","display":"12:    limit_req_zone $binary_remote_addr zone=watch:10m rate=10r/s;\n48:        limit_req zone=watch burst=20 nodelay;"}"#,
            #"{"type":"tool_requested","seq":9,"call_id":"c2","name":"apply_patch","summary":"修改 /etc/nginx/sites-enabled/demo.conf"}"#,
            #"{"type":"tool_started","seq":10,"call_id":"c2"}"#,
            #"{"type":"tool_completed","seq":11,"call_id":"c2","success":true,"output":"修改 /etc/nginx/sites-enabled/demo.conf","display":"修改 /etc/nginx/sites-enabled/demo.conf"}"#,
            #"{"type":"assistant_delta","seq":12,"text":"改好了。核心那段：\n\n```nginx\nlimit_conn_zone $binary_remote_addr zone=watch:10m;\nmap $cookie_gi $gi_gate { default 0; \"\" 1; }\nlocation /watch {\n    limit_conn watch 6;\n    if ($gi_gate) { return 302 /gate?to=$request_uri; }\n}\n```\n\n现在验一下语法。"}"#,
            #"{"type":"tool_requested","seq":13,"call_id":"c3","name":"shell","summary":"nginx -t"}"#,
            #"{"type":"tool_started","seq":14,"call_id":"c3"}"#,
            #"{"type":"tool_completed","seq":15,"call_id":"c3","success":false,"output":"nginx: [emerg] unknown directive \"limit_conn\" in /etc/nginx/sites-enabled/demo.conf:49\nnginx: configuration file /etc/nginx/nginx.conf test failed","display":"nginx: [emerg] unknown directive \"limit_conn\" in /etc/nginx/sites-enabled/demo.conf:49\nnginx: configuration file /etc/nginx/nginx.conf test failed"}"#,
            #"{"type":"assistant_delta","seq":16,"text":"`limit_conn` 模块没编进去。装的多半是 nginx-light，那个包只带最小模块集。有三条路：\n\n1. **换 nginx-extras**：apt 一步到位，带全部动态模块，但会拉进 lua、perl 一堆用不上的东西，镜像大 40 MB 左右。\n2. **只装 libnginx-mod-http-limit-conn**：Debian 把限流模块拆成了单独的包（见 https://packages.debian.org/libnginx-mod-http-limit-conn），装完在 `modules-enabled/` 里 `load_module` 一下就行，改动最小。\n3. **改用 `limit_req` 凑合**：现有模块就有，但按速率不按并发，挡爬虫的效果差一截，不推荐。\n\n我先试第 2 条，装不上再退回第 1 条。另外那份预览我起过了：服务已启动并确认跨命令存活：**http://127.0.0.1:8137/index.html**（根目录 /Users/demo/projects/sample-app，PID 40787 正在 127.0.0.1:8137 监听，返回 200）。"}"#,
            #"{"type":"tool_requested","seq":17,"call_id":"c4","name":"shell","summary":"sudo apt-get install -y nginx-extras"}"#,
            #"{"type":"turn_failed","seq":21,"message":"Selected model is at capacity. Please try a different model."}"#,
            #"{"type":"turn_started","seq":22,"model":"gpt-6-astra"}"#,
            #"{"type":"approval_required","seq":23,"approval_id":"codex-1","call_id":"c4","name":"shell","summary":"cd ~/projects/demo/.work && cat > /tmp/do_delete2.sh <<'EOF'\nset -euo pipefail\ncd ~/projects/demo/.work\nA=_archive-20261012\nrm -f $A/review-sample-pr42.bundle\nrm -rf $A/review-sample-pr42\necho done\nEOF\nbash /tmp/do_delete2.sh —— 批准后归档捡出的副本和 bundle 一起删，原件已推回 review 分支"}"#,
        ]
        let composerOnly = ProcessInfo.processInfo.environment["TEXO_COMPOSER_SHOT"] != nil
        for line in composerOnly ? Array(events.prefix(4)) : events { model.ingestForProbe(line) }
        if ProcessInfo.processInfo.environment["TEXO_COMPOSER_SHOT"] == "busy" {
            model.ingestForProbe(#"{"type":"turn_started","seq":30,"model":"gpt-6-astra"}"#)
        }

        return snapshot(model, defaultPath: "/tmp/texo-agentpane.png")
    }

    @MainActor
    static func openCodeShot() -> Bool {
        var ok = true
        func check(_ what: String, _ pass: Bool) {
            print((pass ? "✓ " : "✗ ") + what)
            ok = ok && pass
        }
        let model = AgentStreamModel(probeSessionID: "opencodeshot")
        var events: [String] = [
            #"{"type":"session_started","seq":1,"agent":"opencode","cwd":"/Users/demo/projects/sample","capabilities":["prompt","images","model_select"]}"#,
            #"{"type":"user_message","seq":2,"text":"现在的ctx opencode界面不能追加信息"}"#,
            #"{"type":"turn_started","seq":3}"#,
        ]
        let steps: [(kind: String, title: String, thought: String, success: Bool?)] = [
            ("search", "steer", "先找面板怎么判断能不能追加：capabilities 里的 steer。", true),
            ("read", "crates/texo-cli/src/opencode_app.rs", "看 OpenCode 的 runtime 报了哪些能力。", true),
            ("read", "app/Sources/TexoApp/AgentStreamPane.swift", "再看输入框什么时候禁用。", true),
            ("execute", "rg -n capabilities crates/texo-cli/src", "确认别的 runtime 怎么报 steer。", true),
            ("search", "session/prompt", "ACP 能不能在 turn 中途再发一条 prompt？", true),
            ("read", "docs/opencode-integration.md", "文档里有没有写过这个限制。", true),
            ("edit", "crates/texo-cli/src/opencode_app.rs", "在 capabilities 里加上 steer，中途来的消息排队。", true),
            ("execute", "cargo build -p texo-cli", "编一下。", true),
            ("execute", "cargo test -p texo-cli opencode", "跑 opencode 那几条测试。", false),
            ("edit", "crates/texo-cli/src/opencode_app.rs", "测试挂在排队顺序上，改成按到达顺序发。", true),
            ("execute", "cargo test -p texo-cli opencode", "再跑一遍。", nil),
        ]
        var seq = 4
        for (i, step) in steps.enumerated() {
            events.append(#"{"type":"reasoning_delta","seq":\#(seq),"item":"oc-1-\#(i)","text":"\#(step.thought)"}"#)
            events.append(#"{"type":"tool_requested","seq":\#(seq + 1),"call_id":"t\#(i)","name":"\#(step.kind)","summary":"\#(step.title)"}"#)
            events.append(#"{"type":"tool_started","seq":\#(seq + 2),"call_id":"t\#(i)"}"#)
            if let success = step.success {
                events.append(#"{"type":"tool_completed","seq":\#(seq + 3),"call_id":"t\#(i)","success":\#(success),"output":"ok"}"#)
            }
            seq += 4
        }
        for line in events { model.ingestForProbe(line) }

        let rows = model.snapshots
        check("用户那句 + 一整组活动 = 2 行（实际 \(rows.count)）", rows.count == 2)
        if case .tools(let group)? = rows.last?.kind {
            check("标题：\(group.headline)",
                  group.headline == "思考 11 次 · 跑了 4 条命令，改了 2 处文件，读了 3 个文件，本地搜索 2 次")
            check("在跑的那一步：\(group.current ?? "nil")",
                  group.current == "正在跑 cargo test -p texo-cli opencode")
            check("组里按顺序排着 22 条（实际 \(group.entries.count)）", group.entries.count == 22)
            check("失败的那条标出来了", group.failed == 1)
            if ProcessInfo.processInfo.environment["TEXO_OPENCODE_SHOT"] == "open" {
                model.toggleGroup(group.key)
                if case .thought(let t)? = group.entries.dropFirst(12).first { model.toggleReasoning(t.id) }
                if case .call(let c)? = group.entries.dropFirst(17).first { model.toggleTool(c.id) }
            }
        } else {
            check("最后一行是一组活动", false)
        }

        let plain = AgentStreamModel(probeSessionID: "opencodeshot-plain")
        for line in [
            #"{"type":"user_message","seq":1,"text":"你好"}"#,
            #"{"type":"reasoning_delta","seq":2,"item":"r","text":"打个招呼就行。"}"#,
            #"{"type":"assistant_delta","seq":3,"item":"a","text":"你好！"}"#,
        ] { plain.ingestForProbe(line) }
        let kinds = plain.snapshots.map { snap -> String in
            switch snap.kind {
            case .user: "user"; case .assistant: "assistant"; case .reasoning: "reasoning"
            case .tools: "tools"; case .notice: "notice"; case .notification: "notification"; case .teamMessage: "teamMessage"; case .plan: "plan"; case .subtasks: "subtasks"; case .error: "error"
            case .browserActivity: "browserActivity"
            }
        }
        check("没有工具的思考单独一行（\(kinds.joined(separator: ",")))",
              kinds == ["user", "reasoning", "assistant"])

        return snapshot(model, defaultPath: "/tmp/texo-opencodepane.png") && ok
    }

    @MainActor
    static func claudeShot() -> Bool {
        if let path = ProcessInfo.processInfo.environment["TEXO_CLAUDE_AUTO_SETUP"] {
            return claudeAutoSetupCheck(path: path)
        }
        if ProcessInfo.processInfo.environment["TEXO_CLAUDE_SHOT"] == "compaction" {
            return claudeCompactionCheck()
        }
        if ProcessInfo.processInfo.environment["TEXO_CLAUDE_SHOT"] == "notification" {
            return claudeTaskNotificationCheck()
        }
        if let path = ProcessInfo.processInfo.environment["TEXO_CLAUDE_QUESTIONNAIRE"] {
            return claudeQuestionnaireCheck(path: path)
        }
        if let path = ProcessInfo.processInfo.environment["TEXO_CLAUDE_MENU"] {
            return claudeLoginCheck(path: path)
        }
        if let path = ProcessInfo.processInfo.environment["TEXO_CLAUDE_EVENTS"] {
            return claudeTmuxCheck(path: path)
        }
        let model = AgentStreamModel(probeSessionID: "claudeshot")
        let variant = ProcessInfo.processInfo.environment["TEXO_CLAUDE_SHOT"] ?? ""
        let plan = variant == "plan"
        let steer = variant == "steer"
        let capabilities = steer
            ? #"["prompt","images","model_select","user_input","permission_mode","steer"]"#
            : #"["prompt","images","model_select","user_input","permission_mode"]"#
        var events: [String] = [
            #"{"type":"session_started","seq":1,"agent":"claude","cwd":"/Users/demo/projects/texo","capabilities":"# + capabilities + "}",
            #"{"type":"title","seq":2,"text":"Claude"}"#,
            #"{"type":"model_catalog","seq":3,"models":[{"id":"claude-fable-5-1","name":"Claude Fable 5.1","description":"最强的一档","efforts":["low","medium","high","xhigh","max"],"default_effort":null,"images":true,"is_default":false},{"id":"claude-opus-5","name":"Claude Opus 5","description":"日常写代码够用","efforts":["low","medium","high","xhigh","max"],"default_effort":null,"images":true,"is_default":false},{"id":"claude-sonnet-5","name":"Claude Sonnet 5","description":"快、便宜","efforts":["low","medium","high","xhigh","max"],"default_effort":null,"images":true,"is_default":false}]}"#,
            #"{"type":"permission_modes","seq":4,"modes":[{"id":"default","name":"默认","description":"按 Claude 的权限规则来，要问的问你"},{"id":"acceptEdits","name":"自动接受改动","description":"改文件不问，跑命令照旧问"},{"id":"plan","name":"计划模式","description":"只读、只出计划"},{"id":"auto","name":"自动判断","description":"由分类器代批"},{"id":"bypassPermissions","name":"全部放行","description":"什么都不问"}]}"#,
            #"{"type":"model_selected","seq":5,"model":"claude-opus-5","effort":"xhigh","effort_costs":{"low":0.67,"medium":0.76,"high":1,"xhigh":1.6,"max":1.7}}"#,
            #"{"type":"permission_mode_selected","seq":6,"mode":"default"}"#,
            #"{"type":"configuration_applied","seq":7,"source":"claude","model":"claude-opus-5","session_id":"a4717f2e"}"#,
            #"{"type":"rate_limit","seq":8,"status":"allowed","five_hour":{"utilization":0.62,"resets_at":1789463400},"seven_day":{"utilization":0.34,"resets_at":1789956000}}"#,
            #"{"type":"user_message","seq":9,"text":"把 Codex 面板那套 tool row 的图标按 Claude 的工具名补齐，然后跑一遍探针。"}"#,
            #"{"type":"turn_started","seq":10,"model":"claude-opus-5","effort":"high"}"#,
            #"{"type":"reasoning_message","seq":11,"item":"t1","text":"先看 toolGlyph 现在认哪些名字，再对照 Claude 的工具清单补。探针是 agentshot，改完直接出图看。"}"#,
            #"{"type":"assistant_delta","seq":12,"item":"m1","text":"先看看面板现在认哪些工具名：\n\n"}"#,
            #"{"type":"tool_requested","seq":13,"call_id":"toolu_1","name":"Grep","summary":"toolGlyph 在 app/Sources/TexoApp"}"#,
            #"{"type":"tool_started","seq":14,"call_id":"toolu_1"}"#,
            #"{"type":"tool_completed","seq":15,"call_id":"toolu_1","success":true,"output":"AgentStreamPane.swift:932:    private func toolGlyph(_ name: String) -> String {","display":"AgentStreamPane.swift:932:    private func toolGlyph(_ name: String) -> String {"}"#,
            #"{"type":"tool_requested","seq":16,"call_id":"toolu_2","name":"Edit","summary":"修改 app/Sources/TexoApp/AgentStreamPane.swift"}"#,
            #"{"type":"tool_started","seq":17,"call_id":"toolu_2"}"#,
            #"{"type":"tool_completed","seq":18,"call_id":"toolu_2","success":true,"output":"The file has been updated.","display":"The file has been updated."}"#,
            #"{"type":"assistant_delta","seq":19,"item":"m2","text":"补了这几组：\n\n| 工具名 | 图标 | 出现在哪 |\n|---|---|---|\n| `MultiEdit` | 铅笔 | 改文件那一行 |\n| `NotebookEdit` | 铅笔 | 同上 |\n| `AskUserQuestion` | 问号 | 问卷卡 |\n\n跑探针之前有一件事要你定：\n\n- 探针出图的路径默认在 `/tmp`，要不要改成 scratchpad？\n- `agentshot` 现在喂的是 Codex 的样本，要不要顺手加一份 Claude 的？"}"#,
        ]
        if variant == "fresh" {
            events = Array(events.prefix(4)) + [
                #"{"type":"model_selected","seq":5,"model":"claude-opus-5[1m]","effort":"medium","effort_costs":{"low":0.67,"medium":0.76,"high":1,"xhigh":1.6,"max":1.7}}"#,
                #"{"type":"permission_mode_selected","seq":6,"mode":"auto"}"#,
                #"{"type":"configuration_applied","seq":7,"source":"claude","model":"claude-opus-5[1m]","session_id":null}"#,
            ]
        } else if steer {
            events.append(#"{"type":"user_message","seq":20,"text":"顺手把 agentshot 也加一份 Claude 样本，出图路径就用 scratchpad。"}"#)
            events.append(#"{"type":"assistant_delta","seq":21,"item":"m3","text":"收到，两件一起做。先补 `claudeShot`，出图路径改成读 `TEXO_SHOT`：\n\n"}"#)
            events.append(#"{"type":"tool_requested","seq":22,"call_id":"toolu_3","name":"Edit","summary":"修改 app/Sources/TexoApp/AgentPaneProbe.swift"}"#)
            events.append(#"{"type":"tool_started","seq":23,"call_id":"toolu_3"}"#)
        } else if plan {
            events.append(#"{"type":"tool_requested","seq":20,"call_id":"toolu_3","name":"ExitPlanMode","summary":"提交计划"}"#)
            events.append(###"{"type":"approval_required","seq":21,"approval_id":"claude-1","call_id":"toolu_3","name":"exit_plan_mode","summary":"## 计划\n\n1. **`toolGlyph`** 补五组 Claude 的工具名，图标沿用现有那几个。\n2. **`AgentPaneProbe`** 加一份 `claudeShot`：同一块面板接 `texo claude-app` 时的样子。\n3. 跑 `TEXO_PROBE=claudeshot` 出图，看标记、权限菜单、问卷卡三处。\n\n不动 `texo codex-app` 那边。"}"###)
        } else {
            events.append(#"{"type":"tool_requested","seq":20,"call_id":"toolu_3","name":"AskUserQuestion","summary":"探针出图放哪儿？；agentshot 要不要加 Claude 样本？"}"#)
            events.append(#"{"type":"user_input_required","seq":21,"request_id":"claude-q1","call_id":"toolu_3","questions":[{"id":"探针出图放哪儿？","header":"出图路径","question":"探针出图放哪儿？","options":[{"label":"/tmp（现状）","description":"和别的探针一致"},{"label":"scratchpad","description":"随 session 走，不会堆在 /tmp"}],"multi_select":false},{"id":"agentshot 要不要加 Claude 样本？","header":"样本","question":"agentshot 要不要加 Claude 样本？","options":[{"label":"加一份单独的 claudeshot","description":"两家各一张"},{"label":"合进 agentshot","description":"一张图两段"}],"multi_select":false}]}"#)
        }
        for line in events { model.ingestForProbe(line) }
        return snapshot(model, defaultPath: "/tmp/texo-claudepane.png")
    }

    @MainActor
    private static func claudeAutoSetupCheck(path: String) -> Bool {
        guard let screen = try? String(contentsOfFile: path, encoding: .utf8),
              let menu = TerminalMenu.parse(screen), menu.autoModeSetup else { return false }
        let model = AgentStreamModel(probeSessionID: "claude-auto-setup")
        defer { model.detach() }
        var sent: [[String: Any]] = []
        var passed = true
        func check(_ name: String, _ value: Bool) { print("\(value ? "PASS" : "FAIL") \(name)"); passed = passed && value }
        func feed(_ screen: String, _ id: String, _ seq: Int) {
            let event: [String: Any] = ["type": "user_input_required", "seq": seq, "request_id": id, "delivery": "async",
                "questions": [], "terminal_interaction": ["kind": "terminal", "title": "Claude Code 需要操作", "screen": screen, "options": []]]
            model.ingestForProbe(String(decoding: try! JSONSerialization.data(withJSONObject: event), as: UTF8.self))
        }
        model.ingestForProbe(#"{"seq":1,"type":"session_started","agent":"claude","capabilities":["user_input"]}"#)
        model.captureTerminalInputForProbe { sent.append($0) }
        feed(screen, "terminal-one", 2)
        guard let initial = model.pendingUserInput else { return false }
        check("old async terminal screen becomes a blocking native setup", !initial.isAsync && initial.terminalCard?.kind == "auto_setup" && initial.terminalCard?.screen.contains("shell history and other repositories") == true)
        check("setup preserves disabled optional scans", initial.terminalCard?.options.map(\.description) == ["Mixed", "false", "false", ""] && sent.isEmpty)
        let restored = AgentStreamModel(probeSessionID: "claude-auto-setup-cache")
        defer { restored.detach() }
        if let data = try? model.cachedPanelForProbe(),
           var cached = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let pending = cached.removeValue(forKey: "pendingUserInput") {
            cached["asyncUserInputs"] = [pending]
            cached["asyncInputSeqs"] = ["terminal-one": 2]
            if let modified = try? JSONSerialization.data(withJSONObject: cached) { try? restored.restorePanelForProbe(modified) }
        }
        check("old cached async setup is restored as blocking", restored.pendingUserInput?.id == initial.id && restored.pendingUserInput?.isAsync == false && restored.asyncUserInputs.isEmpty)
        model.respond(.terminal(.adjust(2, .right)), requestID: initial.id, menuIdentity: menu.identity)
        check("toggle waits for focused row", sent.count == 1 && model.navigatingTerminalMenu)
        let moved = screen.replacingOccurrences(of: "❯ Also scan shell history", with: "  Also scan shell history")
            .replacingOccurrences(of: "  Also scan your other repos", with: "❯ Also scan your other repos")
        feed(moved, "terminal-two", 3)
        let keys = sent.compactMap { ($0["answers"] as? [String: String])?["Claude 需要终端交互"] }
        check("toggle sends one arrow only after focus acknowledgement", keys == ["下一项（↓）", "向右（→）"] && !model.navigatingTerminalMenu)
        let enabled = moved.replacingOccurrences(of: "repos  false", with: "repos  true")
        feed(enabled, "terminal-three", 4)
        guard let next = model.pendingUserInput else { return false }
        check("changed value comes from terminal observation", next.terminalCard?.options[2].description == "true")
        model.respond(.terminal(.choose("menu:3")), requestID: next.id, menuIdentity: next.terminalMenu?.identity)
        let ready = enabled.replacingOccurrences(of: "❯ Also scan your other repos", with: "  Also scan your other repos").replacingOccurrences(of: "  Continue", with: "❯ Continue")
        feed(ready, "terminal-four", 5)
        check("continue waits for the observed Continue row", sent.suffix(2).compactMap { ($0["answers"] as? [String: String])?["Claude 需要终端交互"] } == ["下一项（↓）", "继续（Enter）"])
        feed(screen, "terminal-five", 6)
        if let input = model.pendingUserInput { model.respond(.terminal(.adjust(2, .right)), requestID: input.id, menuIdentity: input.terminalMenu?.identity) }
        let count = sent.count
        feed(moved.replacingOccurrences(of: "history    false", with: "history    true"), "terminal-six", 7)
        check("changed settings stop navigation before any toggle", sent.count == count && !model.navigatingTerminalMenu)
        feed(screen, "terminal-final", 8)
        return snapshot(model, defaultPath: "/tmp/texo-claude-auto-setup.png") && passed
    }

    @MainActor
    static func steerCheck() -> Bool {
        var ok = true
        func check(_ name: String, _ condition: Bool) {
            print(condition ? "✓ \(name)" : "✗ \(name)")
            ok = ok && condition
        }
        let steer = AgentStreamModel(probeSessionID: "steer")
        steer.ingestForProbe(#"{"type":"session_started","seq":1,"agent":"claude","cwd":"/w","capabilities":["prompt","cancel","steer"]}"#)
        steer.ingestForProbe(#"{"type":"configuration_applied","seq":2,"model":"claude-opus-5"}"#)
        check("没在跑：能发", steer.configurationReady && steer.canAcceptPrompt)
        steer.ingestForProbe(#"{"type":"user_message","seq":3,"text":"跑一下测试"}"#)
        steer.ingestForProbe(#"{"type":"turn_started","seq":4,"model":"claude-opus-5"}"#)
        check("在跑、runtime 能追加：还能发", steer.busy && steer.supportsSteer && steer.canAcceptPrompt && steer.canEditDraft)
        steer.ingestForProbe(#"{"type":"user_message","seq":5,"text":"顺便看下 lint"}"#)
        check("追加的那句进了对话、turn 没重开", steer.messages.filter { $0.role == .user }.count == 2 && steer.busy)
        steer.ingestForProbe(#"{"type":"tool_requested","seq":6,"call_id":"c1","name":"Bash","summary":"cargo test"}"#)
        steer.ingestForProbe(#"{"type":"approval_required","seq":7,"approval_id":"a1","call_id":"c1","name":"Bash","summary":"cargo test"}"#)
        check("审批悬着：只锁发送，保留草稿输入", !steer.canAcceptPrompt && steer.canEditDraft)
        steer.ingestForProbe(#"{"type":"approval_resolved","seq":8,"approval_id":"a1","call_id":"c1","decision":"allow_once"}"#)
        check("批完：又能发", steer.canAcceptPrompt)
        steer.ingestForProbe(#"{"type":"user_input_required","seq":9,"request_id":"q1","call_id":"c2","questions":[{"id":"哪个？","header":"选","question":"哪个？","options":[{"label":"A","description":""}],"multi_select":false}]}"#)
        check("问卷悬着：只锁发送，保留草稿输入", !steer.canAcceptPrompt && steer.canEditDraft)
        steer.ingestForProbe(#"{"type":"user_input_resolved","seq":10,"request_id":"q1","call_id":"c2","answers":{"哪个？":"A"}}"#)
        check("答完：又能发", steer.canAcceptPrompt)
        steer.ingestForProbe(#"{"type":"turn_completed","seq":11}"#)
        check("跑完：不忙、能发", !steer.busy && steer.canAcceptPrompt)

        let plain = AgentStreamModel(probeSessionID: "plain")
        plain.ingestForProbe(#"{"type":"session_started","seq":1,"agent":"deepseek","cwd":"/w","capabilities":["prompt","cancel"]}"#)
        plain.ingestForProbe(#"{"type":"configuration_applied","seq":2,"model":"gpt-5.6-terra"}"#)
        plain.ingestForProbe(#"{"type":"turn_started","seq":3,"model":"gpt-5.6-terra"}"#)
        check("没报 steer 的 runtime 在跑：锁发送但可写草稿", plain.busy && !plain.supportsSteer && !plain.canAcceptPrompt && plain.canEditDraft)
        plain.ingestForProbe(#"{"type":"turn_completed","seq":4}"#)
        check("跑完解锁", plain.canAcceptPrompt)
        return ok
    }

    ///
    @MainActor
    static func effortCheck() -> Bool {
        var ok = true
        func check(_ name: String, _ condition: Bool) {
            print(condition ? "✓ \(name)" : "✗ \(name)")
            ok = ok && condition
        }
        let five = ["low", "medium", "high", "xhigh", "max"]
        let claudeCatalog = #"{"type":"model_catalog","seq":2,"models":[{"id":"claude-fable-5-1","name":"Claude Fable 5.1","description":"","efforts":["low","medium","high","xhigh","max"],"default_effort":null,"images":true,"is_default":false},{"id":"claude-opus-5","name":"Claude Opus 5","description":"","efforts":["low","medium","high","xhigh","max"],"default_effort":null,"images":true,"is_default":false},{"id":"claude-sonnet-5","name":"Claude Sonnet 5","description":"","efforts":["low","medium","high","xhigh","max"],"default_effort":null,"images":true,"is_default":false}]}"#

        let fresh = AgentStreamModel(probeSessionID: "effort-fresh")
        fresh.ingestForProbe(#"{"type":"session_started","seq":1,"agent":"claude","cwd":"/w","capabilities":["prompt","model_select"]}"#)
        fresh.ingestForProbe(claudeCatalog)
        check("还没报过模型：五档照画", fresh.effortsForSelectedModel == five)

        let variant = AgentStreamModel(probeSessionID: "effort-variant")
        variant.ingestForProbe(#"{"type":"session_started","seq":1,"agent":"claude","cwd":"/w","capabilities":["prompt","model_select"]}"#)
        variant.ingestForProbe(claudeCatalog)
        variant.ingestForProbe(#"{"type":"model_selected","seq":3,"model":"claude-opus-5[1m]","effort":null}"#)
        check("目录外的变体 id：五档照画", variant.effortsForSelectedModel == five)
        check("显示的还是 claude 报的那个 id", variant.selectedModel == "claude-opus-5[1m]")
        check("变体 id 显示成「基础名 · 后缀」", variant.modelName == "Claude Opus 5 · 1M")
        check("对不上基础模型的就照原样", variant.displayName(of: "claude-x[1m]") == "claude-x[1m]")

        let exact = AgentStreamModel(probeSessionID: "effort-exact")
        exact.ingestForProbe(#"{"type":"session_started","seq":1,"agent":"claude","cwd":"/w","capabilities":["prompt","model_select"]}"#)
        exact.ingestForProbe(claudeCatalog)
        exact.ingestForProbe(#"{"type":"model_selected","seq":3,"model":"claude-sonnet-5","effort":"high"}"#)
        check("目录里对得上：用那条自己的", exact.effortsForSelectedModel == five)

        let mixed = AgentStreamModel(probeSessionID: "effort-mixed")
        mixed.ingestForProbe(#"{"type":"session_started","seq":1,"agent":"codex","cwd":"/w","capabilities":["prompt","model_select"]}"#)
        mixed.ingestForProbe(#"{"type":"model_catalog","seq":2,"models":[{"id":"astra","name":"Astra","description":"","efforts":["low","medium","high","xhigh","max","ultra"],"default_effort":"medium","images":true,"is_default":true},{"id":"gpt-5.5","name":"5.5","description":"","efforts":["low","medium","high","xhigh"],"default_effort":"medium","images":true,"is_default":false}]}"#)
        mixed.ingestForProbe(#"{"type":"model_selected","seq":3,"model":"某个目录外的","effort":null}"#)
        check("档位各不相同又对不上：不瞎给", mixed.effortsForSelectedModel.isEmpty)

        let mixedClaude = #"""
        {"type":"model_catalog","seq":2,"models":[{"id":"claude-opus-5-5","name":"Opus 5.5","description":"","efforts":["low","medium","high","xhigh","max","ultracode"],"default_effort":"medium","images":true,"is_default":false},{"id":"claude-opus-5","name":"Opus 5","description":"","efforts":["low","medium","high","xhigh","max","ultracode"],"default_effort":"high","images":true,"is_default":true},{"id":"claude-opus-4-6","name":"Opus 4.6","description":"","efforts":["low","medium","high","max"],"default_effort":"high","images":true,"is_default":false},{"id":"claude-haiku-4-5","name":"Haiku 4.5","description":"","efforts":[],"default_effort":null,"images":true,"is_default":false}]}
        """#
        let six = ["low", "medium", "high", "xhigh", "max", "ultracode"]

        let mixedFresh = AgentStreamModel(probeSessionID: "effort-mixed-fresh")
        mixedFresh.ingestForProbe(#"{"type":"session_started","seq":1,"agent":"claude","cwd":"/w","capabilities":["prompt","model_select"]}"#)
        mixedFresh.ingestForProbe(mixedClaude)
        check("混代目录 + 还没报过模型：按机器默认那条画", mixedFresh.effortsForSelectedModel == six)

        let mixedVariant = AgentStreamModel(probeSessionID: "effort-mixed-variant")
        mixedVariant.ingestForProbe(#"{"type":"session_started","seq":1,"agent":"claude","cwd":"/w","capabilities":["prompt","model_select"]}"#)
        mixedVariant.ingestForProbe(mixedClaude)
        mixedVariant.ingestForProbe(#"{"type":"model_selected","seq":3,"model":"claude-opus-5[1m]","effort":null}"#)
        check("混代目录 + 变体 id：落回基础模型那条", mixedVariant.effortsForSelectedModel == six)

        let oldGen = AgentStreamModel(probeSessionID: "effort-old-gen")
        oldGen.ingestForProbe(#"{"type":"session_started","seq":1,"agent":"claude","cwd":"/w","capabilities":["prompt","model_select"]}"#)
        oldGen.ingestForProbe(mixedClaude)
        oldGen.ingestForProbe(#"{"type":"model_selected","seq":3,"model":"claude-opus-4-6","effort":"high"}"#)
        check("上一代那条没有 xhigh：菜单里也不许有", oldGen.effortsForSelectedModel == ["low", "medium", "high", "max"])

        let noEffort = AgentStreamModel(probeSessionID: "effort-none")
        noEffort.ingestForProbe(#"{"type":"session_started","seq":1,"agent":"claude","cwd":"/w","capabilities":["prompt","model_select"]}"#)
        noEffort.ingestForProbe(mixedClaude)
        noEffort.ingestForProbe(#"{"type":"model_selected","seq":3,"model":"claude-haiku-4-5","effort":null}"#)
        check("不吃强度的模型：干脆不画强度菜单", noEffort.effortsForSelectedModel.isEmpty)

        check("中英并排", AgentPresentation.effortName("xhigh") == "更高 xhigh")
        check("认不得的档位只出原名，不重复", AgentPresentation.effortName("weird") == "weird")
        check("default 显示成「默认」", AgentPresentation.effortName("default") == "默认")
        check("default 整行不重复原名", AgentPresentation.effortMenuTitle("default", agent: "opencode", costs: [:]) == "默认")

        let costs = ["low": 0.47, "high": 1.0, "xhigh": 2.41, "max": 5.59]
        check("正好 1× 的不出声", AgentPresentation.effortCostNote("high", costs: costs) == nil)
        check("更费的标出倍数", AgentPresentation.effortCostNote("max", costs: costs) == "5.59×")
        check("整数倍不拖小数点", AgentPresentation.effortCostNote("x", costs: ["x": 2.0]) == "2×")
        check("更省的也标", AgentPresentation.effortCostNote("low", costs: costs) == "0.47×")
        check("没有这一档的数就不说", AgentPresentation.effortCostNote("medium", costs: costs) == nil)

        check("claude 整行：名字 + 它自己的说法 + 倍数", AgentPresentation.effortMenuTitle("max", agent: "claude", costs: costs) == "最高 max · 最深推理；易过度思考，慎用 · 5.59×")
        check("基准档不写倍数，说明还在", AgentPresentation.effortMenuTitle("high", agent: "claude", costs: costs) == "高 high · 实现全面，测试与文档充分")
        check("没有倍数就只剩名字和说明", AgentPresentation.effortMenuTitle("medium", agent: "claude", costs: costs) == "中 medium · 常规实现，带标准测试")
        check("两家说的不是一回事", AgentPresentation.effortMenuTitle("low", agent: "codex", costs: [:]) == "低 low · 回答快，推理轻")

        let notes = ["low": "Fast responses with lighter reasoning"]
        check("中文压过 runtime 给的英文原文",
              AgentPresentation.effortMenuTitle("low", agent: "codex", costs: [:], notes: notes) == "低 low · 回答快，推理轻")
        check("认不得的家就用 runtime 给的原文",
              AgentPresentation.effortMenuTitle("low", agent: "opencode", costs: [:], notes: notes) == "低 low · Fast responses with lighter reasoning")
        check("认不得的档位才退回原文",
              AgentPresentation.effortMenuTitle("zzz", agent: "codex", costs: [:], notes: ["zzz": "Something new"]) == "zzz · Something new")
        check("三段都在时的次序",
              AgentPresentation.effortMenuTitle("low", agent: "claude", costs: ["low": 0.47], notes: notes) == "低 low · 直接实现，开销最小 · 0.47×")
        let cx = AgentStreamModel(probeSessionID: "effort-codex")
        cx.ingestForProbe(#"{"type":"session_started","seq":1,"agent":"codex","cwd":"/w","capabilities":["prompt","model_select"]}"#)
        cx.ingestForProbe(#"{"type":"model_selected","seq":2,"model":"gpt-6-astra","effort":"high","effort_notes":{"high":"Greater reasoning depth for complex problems"}}"#)
        check("说明从事件里收下来", cx.effortNotes["high"] == "Greater reasoning depth for complex problems")

        let flat = AgentStreamModel(probeSessionID: "effort-flat")
        flat.ingestForProbe(#"{"type":"session_started","seq":1,"agent":"codex","cwd":"/w","capabilities":["prompt","model_select"]}"#)
        flat.ingestForProbe(#"{"type":"model_catalog","seq":2,"models":[{"id":"gpt-6-astra","name":"GPT-6-Astra","description":"","efforts":["low","high","xhigh"],"default_effort":"medium","images":true,"is_default":true}]}"#)
        flat.ingestForProbe(#"{"type":"model_selected","seq":3,"model":"gpt-6-astra","effort":"high","effort_costs":{"low":1,"high":1,"xhigh":1}}"#)
        flat.ingestForProbe(#"{"type":"model_selected","seq":4,"model":"gpt-6-astra","effort":"high","effort_costs":{"xhigh":1},"effort_notes":{"xhigh":"Extra high reasoning depth"}}"#)
        check("同价那家不写倍数",
              AgentPresentation.effortMenuTitle("xhigh", agent: "codex", costs: flat.effortCosts, notes: flat.effortNotes) == "更高 xhigh · 复杂问题，推理格外深")

        let live = AgentStreamModel(probeSessionID: "effort-costs")
        live.ingestForProbe(#"{"type":"session_started","seq":1,"agent":"claude","cwd":"/w","capabilities":["prompt","model_select"]}"#)
        live.ingestForProbe(#"{"type":"model_selected","seq":2,"model":"claude-sonnet-5","effort":"high","effort_costs":{"low":0.47,"high":1,"max":5.59}}"#)
        check("倍数从事件里收下来", live.effortCosts["max"] == 5.59 && live.effortCosts["low"] == 0.47)

        check("专名不并排写两遍", AgentPresentation.effortName("ultracode") == "Ultracode")
        check("ultracode 仍然光一个名字", AgentPresentation.effortMenuTitle("ultracode", agent: "claude", costs: costs) == "Ultracode")
        let ultra = AgentStreamModel(probeSessionID: "effort-ultra")
        ultra.ingestForProbe(#"{"type":"session_started","seq":1,"agent":"claude","cwd":"/w","capabilities":["prompt","model_select"]}"#)
        ultra.ingestForProbe(#"{"type":"model_catalog","seq":2,"models":[{"id":"claude-opus-5","name":"Claude Opus 5","description":"","efforts":["low","medium","high","xhigh","max","ultracode"],"default_effort":null,"images":true,"is_default":false}]}"#)
        ultra.ingestForProbe(#"{"type":"model_selected","seq":3,"model":"claude-opus-5[1m]","effort":"ultracode"}"#)
        check("菜单上有第六项", ultra.effortsForSelectedModel.last == "ultracode")
        check("chip 上就是它", ultra.selectedEffort == "ultracode")

        var fromCtx: [String: [String: Double]]?
        var ctxDefault: String??
        Task {
            let (table, fallback) = await AgentStreamModel.readCtxCosts()
            fromCtx = table
            ctxDefault = .some(fallback)
        }
        let deadline = Date().addingTimeInterval(30)
        while fromCtx == nil, Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.1))
        }
        let table = fromCtx ?? [:]
        check("texo 问得到这台机器的表", table["claude-opus-5"]?["max"] != nil)
        check("变体后缀落回基础模型", AgentStreamModel.baseModel("claude-opus-5[1m]") == "claude-opus-5")
        let fallbackModel = (ctxDefault ?? nil) ?? nil
        check("texo 报得出默认模型", fallbackModel != nil)
        check("模型未知时按默认模型挑那一行",
              !AgentStreamModel.row(table, for: nil ?? fallbackModel).isEmpty)
        check("模型未知又没有默认就空着", AgentStreamModel.row(table, for: nil).isEmpty)
        if let row = table["claude-opus-5"] {
            check("拼得出整行", AgentPresentation.effortMenuTitle("max", agent: "claude", costs: row) == "最高 max · 最深推理；易过度思考，慎用 · 1.7×")
        } else {
            check("拼得出整行", false)
        }


        return ok
    }

    /// MCP confirmation and cache compatibility (`TEXO_PROBE=agentmcpapproval`).
    @MainActor
    static func mcpApprovalCheck() -> Bool {
        var ok = true
        func check(_ name: String, _ pass: Bool) {
            print(pass ? "PASS \(name)" : "FAIL \(name)"); ok = ok && pass
        }
        let model = AgentStreamModel(probeSessionID: "mcp-approval")
        model.ingestForProbe(#"{"type":"session_started","seq":1,"agent":"codex"}"#)
        model.ingestForProbe(#"{"type":"turn_started","seq":2}"#)
        model.ingestForProbe(#"{"type":"tool_requested","seq":3,"call_id":"mcp1","name":"Computer Use"}"#)
        model.ingestForProbe(#"{"type":"approval_required","seq":4,"approval_id":"a1","call_id":"mcp1","name":"Computer Use","summary":"Allow ctx (dev)?","allowed_decisions":["allow_once","deny"]}"#)
        check("MCP approval appears with its app description", model.pendingApproval?.summary == "Allow ctx (dev)?")
        check("one-off permission keeps its decision restriction", model.pendingApproval?.allowedDecisions == ["allow_once", "deny"])
        let restored = AgentStreamModel(probeSessionID: "mcp-approval-restored")
        do {
            try restored.restorePanelForProbe(model.cachedPanelForProbe())
            check("cached approval preserves decision restriction", restored.pendingApproval?.allowedDecisions == ["allow_once", "deny"])
            let legacy = Data(#"{"id":"old","callID":"old","name":"shell","summary":"command"}"#.utf8)
            let old = try JSONDecoder().decode(AgentStreamApproval.self, from: legacy)
            check("old approval caches remain readable", old.allowedDecisions == nil)
        } catch { check("approval cache decoding: \(error)", false) }
        model.ingestForProbe(#"{"type":"approval_resolved","seq":5,"approval_id":"a1","call_id":"mcp1","decision":"allow_once"}"#)
        model.ingestForProbe(#"{"type":"tool_completed","seq":6,"call_id":"mcp1","success":true,"display":"已允许"}"#)
        check("resolved authorization closes its card and tool", model.pendingApproval == nil && model.messages.last?.tool?.phase == .done(success: true))
        return ok
    }

    /// Run with `TEXO_PROBE=panestate`.
    ///
    @MainActor
    static func stateCheck() -> Bool {
        var ok = TranscriptUnseenProbe.run()
        func check(_ name: String, _ condition: Bool) {
            print(condition ? "✓ \(name)" : "✗ \(name)")
            ok = ok && condition
        }

        let model = AgentStreamModel(probeSessionID: "panestate")
        model.ingestForProbe(
            #"{"type":"session_started","seq":1,"agent":"claude","cwd":"/w","capabilities":["prompt","cancel"]}"#
        )
        model.ingestForProbe(#"{"type":"configuration_applied","seq":2,"model":"claude-opus-5"}"#)
        var seq = 3
        for i in 0..<14 {
            model.ingestForProbe(
                #"{"type":"user_message","seq":\#(seq),"text":"第 \#(i) 件事：把这一段改掉。"}"#
            )
            seq += 1
            model.ingestForProbe(
                #"{"type":"assistant_delta","seq":\#(seq),"item":"m\#(i)","text":"好的，第 \#(i) 段的改法是先看现在怎么写的，再动手。这一句故意写长一点，好让这段对话滚得起来。"}"#
            )
            seq += 1
        }
        let longOutput = (0..<20).map { "输出的第 \($0) 行" }.joined(separator: "\\n")
        model.ingestForProbe(
            #"{"type":"tool_requested","seq":\#(seq),"call_id":"c1","name":"shell","summary":"grep -n pane app/Sources"}"#
        )
        seq += 1
        model.ingestForProbe(#"{"type":"tool_started","seq":\#(seq),"call_id":"c1"}"#)
        seq += 1
        model.ingestForProbe(
            #"{"type":"tool_completed","seq":\#(seq),"call_id":"c1","success":true,"output":"\#(longOutput)","display":"\#(longOutput)"}"#
        )

        let size = NSSize(width: 860, height: 620)
        let window = StateWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: size.width, height: size.height),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        defer { window.orderOut(nil) }
        let firstLayout = AgentTranscriptLayout()
        let first = NSHostingView(rootView: AgentStreamView(model: model, layout: firstLayout))
        first.frame = NSRect(origin: .zero, size: size)
        window.contentView = first
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        let outside = NSScreen.screens.allSatisfy { !window.frame.intersects($0.frame) }
        check("状态检查窗口保持在屏外", outside)
        guard outside else { return false }
        window.orderFront(nil)
        ProbeSupport.settle(0.8)

        guard let transcript = anyTranscriptScroller(in: first) else {
            print("✗ 找不到对话那只 NSScrollView —— SwiftUI 换实现了？")
            return false
        }
        let reach = (transcript.documentView?.frame.height ?? 0) - transcript.contentView.bounds.height
        guard reach > 200 else {
            print("  （这段对话才 \(reach) 点的富余，根本滚不动，这一趟什么都没验到）")
            return false
        }
        func tailGap(_ scroll: NSScrollView, _ layout: AgentTranscriptLayout) -> CGFloat? {
            ProbeSupport.transcriptEndY(in: scroll, edge: layout.bottomEdge).map { $0 - scroll.contentView.bounds.maxY }
        }
        func label(_ gap: CGFloat?) -> String { gap.map { String(format: "%.1f", $0) } ?? "未测量" }
        func follows(_ scroll: NSScrollView, _ layout: AgentTranscriptLayout) -> Bool {
            tailGap(scroll, layout).map { abs($0) < 2 } ?? false
        }
        let docHeight = transcript.documentView?.frame.height ?? 0
        print("TRACE state initial estimatedGap=\(docHeight - transcript.contentView.bounds.maxY), actualGap=\(ProbeSupport.transcriptEndY(in: transcript, edge: firstLayout.bottomEdge).map { $0 - transcript.contentView.bounds.maxY } as Any), latest=\(model.rows.last.flatMap { firstLayout.history.viewportOffset(for: $0.id) } as Any)")
        if let path = ProcessInfo.processInfo.environment["TEXO_SHOT"], let rep = first.bitmapImageRepForCachingDisplay(in: first.bounds) {
            first.cacheDisplay(in: first.bounds, to: rep)
            if let data = rep.representation(using: .png, properties: [:]) { try? data.write(to: URL(fileURLWithPath: path + ".initial.png")) }
        }
        // A lazy document's estimated extent is not its actual tail. Missing
        // measurement fails; assert the rendered end instead of allowing 24pt.
        check("开场落在底部（实际离底 \(label(tailGap(transcript, firstLayout))) 点）", follows(transcript, firstLayout))
        check("贴着底时不记落点", model.scrollOffset == nil)

        // The offscreen probe cannot synthesize responsive wheel scrolling.
        // Move the real clip, then post AppKit's user-scroll notification.
        let away = (reach / 2).rounded()
        TranscriptScrollProbe.userScroll(transcript, to: away)
        ProbeSupport.settle(0.4)
        check("人滚上去之后记下了落点（落点 \(model.scrollOffset.map { String(Int($0)) } ?? "nil")，实际停在 \(Int(transcript.contentView.bounds.origin.y))）",
              model.scrollOffset != nil
                  && abs(model.scrollOffset! - transcript.contentView.bounds.origin.y) < 3)

        let parked = transcript.contentView.bounds.origin.y
        guard let parkedAnchor = model.viewportAnchor,
              let visibleAnchor = firstLayout.history.controller?.captureAnchor() else {
            check("记录的阅读锚点可由实际视口测量", false); return false
        }
        check("记录的阅读锚点对应实际消息、字符和视口偏移",
              parkedAnchor.id == visibleAnchor.id && parkedAnchor.character == visibleAnchor.character
                && abs(parkedAnchor.offset - visibleAnchor.offset) < 2)
        if let path = ProcessInfo.processInfo.environment["TEXO_SHOT"] {
            shoot(first, to: path + ".reading-before.png", what: "切换前阅读位置")
        }

        guard let input = textView(in: first) else {
            print("✗ 找不到输入框那只 NSTextView")
            return false
        }
        window.makeFirstResponder(input)
        input.insertText("这句话还没发出去", replacementRange: NSRange(location: 0, length: 0))
        ProbeSupport.settle(0.3)
        check("草稿记进了 model", model.composer.draft == "这句话还没发出去")

        guard let toolID = model.messages.first(where: { $0.role == .tool })?.id else {
            print("✗ 样本里没有工具调用")
            return false
        }
        model.toggleGroup(toolID)
        model.toggleTool(toolID)
        ProbeSupport.settle(0.15)

        window.contentView = NSHostingView(rootView: Color.clear.frame(width: size.width, height: size.height))
        ProbeSupport.settle(0.4)

        let restoredLayout = AgentTranscriptLayout()
        let again = NSHostingView(rootView: AgentStreamView(model: model, layout: restoredLayout))
        again.frame = NSRect(origin: .zero, size: size)
        window.contentView = again
        ProbeSupport.settle(1.0)

        check("草稿还在", textView(in: again)?.string == "这句话还没发出去")
        guard let back = anyTranscriptScroller(in: again) else {
            print("✗ 切回来之后找不到对话那只 NSScrollView")
            return false
        }
        // Lazy native document coordinates can change after remounting.
        // Verify the actual visible message and character, not the estimate.
        var restoredAnchor: TranscriptViewportAnchor?
        let landed = ProbeSupport.waitFor(timeout: 2) {
            restoredAnchor = restoredLayout.history.controller?.captureAnchor()
            guard let restoredAnchor else { return false }
            return restoredAnchor.id == parkedAnchor.id && restoredAnchor.character == parkedAnchor.character
                && abs(restoredAnchor.offset - parkedAnchor.offset) < 2
        }
        print("TRACE remount origin=\(parked) → \(back.contentView.bounds.minY), anchor=\(parkedAnchor) → \(String(describing: restoredAnchor))")
        check("切回后同一消息、字符和视口偏移保持（容差 2 点）", landed)
        if let path = ProcessInfo.processInfo.environment["TEXO_SHOT"] {
            shoot(again, to: path + ".reading-after.png", what: "切换后阅读位置")
        }
        // Realize the expanded tool group and verify its actual rendered output.
        // A lazy document's total estimated height cannot prove expansion state.
        func containsToolOutput(_ item: Any) -> Bool {
            var visited = Set<ObjectIdentifier>()
            func walk(_ item: Any) -> Bool {
                guard let object = item as? NSObject, visited.insert(ObjectIdentifier(object)).inserted else { return false }
                if let text = object as? NSTextView, text.string.contains("输出的第 19 行") { return true }
                if let view = object as? NSView, view.subviews.contains(where: walk) { return true }
                let value = NSSelectorFromString("accessibilityValue")
                if object.responds(to: value), let string = object.perform(value)?.takeUnretainedValue() as? String,
                   string.contains("输出的第 19 行") { return true }
                let children = NSSelectorFromString("accessibilityChildren")
                if object.responds(to: children), let values = object.perform(children)?.takeUnretainedValue() as? [Any] {
                    return values.contains(where: walk)
                }
                return false
            }
            return walk(item)
        }
        model.jumpToBottom()
        let expandedOutput = ProbeSupport.waitFor(timeout: 2) { containsToolOutput(again) }
        check("展开的那组还开着，重建后能看到完整工具输出", expandedOutput)

        //
        window.contentView = NSHostingView(rootView: Color.clear.frame(width: size.width, height: size.height))
        ProbeSupport.settle(0.3)

        let clean = AgentStreamModel(probeSessionID: "panestate-clean")
        clean.ingestForProbe(
            #"{"type":"session_started","seq":1,"agent":"claude","cwd":"/w","capabilities":["prompt","cancel"]}"#
        )
        clean.ingestForProbe(#"{"type":"configuration_applied","seq":2,"model":"claude-opus-5"}"#)
        var s2 = 3
        for i in 0..<14 {
            clean.ingestForProbe(#"{"type":"user_message","seq":\#(s2),"text":"第 \#(i) 件事：把这一段改掉。"}"#)
            s2 += 1
            clean.ingestForProbe(
                #"{"type":"assistant_delta","seq":\#(s2),"item":"m\#(i)","text":"好的，第 \#(i) 段的改法是先看现在怎么写的，再动手。这一句故意写长一点，好让这段对话滚得起来。"}"#
            )
            s2 += 1
        }

        let firstOpen = NSHostingView(rootView: AgentStreamView(model: clean))
        firstOpen.frame = NSRect(origin: .zero, size: size)
        window.contentView = firstOpen
        ProbeSupport.settle(0.8)
        check("没滚过：摆开之后不记落点", clean.scrollOffset == nil)

        window.contentView = NSHostingView(rootView: Color.clear.frame(width: size.width, height: size.height))
        ProbeSupport.settle(0.4)
        check("没滚过：拆掉之后仍然不记落点（记了就会下次开在顶上）", clean.scrollOffset == nil)

        let reopenLayout = AgentTranscriptLayout()
        let reopen = NSHostingView(rootView: AgentStreamView(model: clean, layout: reopenLayout))
        reopen.frame = NSRect(origin: .zero, size: size)
        window.contentView = reopen
        ProbeSupport.settle(1.0)
        if let scroller = anyTranscriptScroller(in: reopen) {
            check("没滚过：再打开还是落在底部（实际离底 \(label(tailGap(scroller, reopenLayout))) 点）", follows(scroller, reopenLayout))
        } else {
            check("没滚过：再打开还是落在底部", false)
        }

        //
        window.contentView = NSHostingView(rootView: Color.clear.frame(width: size.width, height: size.height))
        ProbeSupport.settle(0.3)

        let live = AgentStreamModel(probeSessionID: "panestate-live")
        live.ingestForProbe(
            #"{"type":"session_started","seq":1,"agent":"claude","cwd":"/w","capabilities":["prompt","cancel"]}"#
        )
        live.ingestForProbe(#"{"type":"configuration_applied","seq":2,"model":"claude-opus-5"}"#)

        let streaming = NSHostingView(rootView: AgentStreamView(model: live))
        streaming.frame = NSRect(origin: .zero, size: size)
        window.contentView = streaming
        ProbeSupport.settle(0.5)

        var s3 = 3
        for i in 0..<20 {
            live.ingestForProbe(#"{"type":"user_message","seq":\#(s3),"text":"第 \#(i) 件事：把这一段改掉。"}"#)
            s3 += 1
            live.ingestForProbe(
                #"{"type":"assistant_delta","seq":\#(s3),"item":"m\#(i)","text":"好的，第 \#(i) 段的改法是先看现在怎么写的，再动手。这一句故意写长一点，好让这段对话滚得起来。"}"#
            )
            s3 += 1
            ProbeSupport.settle(0.05)   // Let layout and the 0.15-second scroll animation start.
        }
        ProbeSupport.settle(0.5)
        check("回放期间不记落点（记了下次开就从头滚到尾）—— 此刻 \(live.scrollOffset.map { String(Int($0)) } ?? "nil")",
              live.scrollOffset == nil)

        window.contentView = NSHostingView(rootView: Color.clear.frame(width: size.width, height: size.height))
        ProbeSupport.settle(0.4)
        let afterLayout = AgentTranscriptLayout()
        let after = NSHostingView(rootView: AgentStreamView(model: live, layout: afterLayout))
        after.frame = NSRect(origin: .zero, size: size)
        window.contentView = after
        ProbeSupport.settle(1.0)
        if let scroller = anyTranscriptScroller(in: after) {
            check("回放过的会话再打开，落在底部（实际离底 \(label(tailGap(scroller, afterLayout))) 点）", follows(scroller, afterLayout))
        } else {
            check("回放过的会话再打开，落在底部", false)
        }

        //
        window.contentView = NSHostingView(rootView: Color.clear.frame(width: size.width, height: size.height))
        ProbeSupport.settle(0.3)

        let held = AgentStreamModel(probeSessionID: "panestate-held")
        held.ingestForProbe(
            #"{"type":"session_started","seq":1,"agent":"claude","cwd":"/w","capabilities":["prompt","cancel"]}"#
        )
        held.ingestForProbe(#"{"type":"configuration_applied","seq":2,"model":"claude-opus-5"}"#)
        var s4 = 3
        for i in 0..<14 {
            held.ingestForProbe(#"{"type":"user_message","seq":\#(s4),"text":"第 \#(i) 件事：把这一段改掉。"}"#)
            s4 += 1
            held.ingestForProbe(
                #"{"type":"assistant_delta","seq":\#(s4),"item":"m\#(i)","text":"好的，第 \#(i) 段的改法是先看现在怎么写的，再动手。这一句故意写长一点，好让这段对话滚得起来。"}"#
            )
            s4 += 1
        }

        let heldLayout = AgentTranscriptLayout()
        let holding = NSHostingView(rootView: AgentStreamView(model: held, layout: heldLayout))
        holding.frame = NSRect(origin: .zero, size: size)
        window.contentView = holding
        ProbeSupport.settle(0.8)
        guard let heldScroller = anyTranscriptScroller(in: holding) else {
            print("✗ 找不到对话那只 NSScrollView")
            return false
        }
        let heldReach = (heldScroller.documentView?.frame.height ?? 0) - heldScroller.contentView.bounds.height
        guard heldReach > 200 else {
            print("  （这段对话才 \(heldReach) 点的富余，滚不动，第 4 段什么都没验到）")
            return false
        }

        TranscriptScrollProbe.userScroll(heldScroller, to: (heldReach / 2).rounded())
        ProbeSupport.settle(0.4)
        check("人翻上去了（落点 \(held.scrollOffset.map { String(Int($0)) } ?? "nil")）", held.scrollOffset != nil)
        check("这会儿还没有落下的东西", !held.unseen.any)

        let parkedY = heldScroller.contentView.bounds.origin.y
        for i in 14..<17 {
            held.ingestForProbe(#"{"type":"user_message","seq":\#(s4),"text":"第 \#(i) 件事：把这一段也改掉。"}"#)
            s4 += 1
            held.ingestForProbe(
                #"{"type":"assistant_delta","seq":\#(s4),"item":"m\#(i)","text":"好的，第 \#(i) 段也照着改，这一句同样写长一点。"}"#
            )
            s4 += 1
            ProbeSupport.settle(0.2)
        }
        ProbeSupport.settle(0.5)
        check("新消息没把画面拽走（还停在 \(Int(heldScroller.contentView.bounds.origin.y))，人走时是 \(Int(parkedY))）",
              abs(heldScroller.contentView.bounds.origin.y - parkedY) < 3)
        check("落下的条数数对了（提示上写 \(held.unseen.count) 条，实际来了 6 条）", held.unseen.count == 6)

        if let rep = holding.bitmapImageRepForCachingDisplay(in: holding.bounds) {
            holding.cacheDisplay(in: holding.bounds, to: rep)
            if let data = rep.representation(using: .png, properties: [:]) {
                let path = ProcessInfo.processInfo.environment["TEXO_SHOT"] ?? "/tmp/texo-unseen.png"
                try? data.write(to: URL(fileURLWithPath: path))
                print("  提示那一版画在 \(path)")
            }
        }

        held.markSeen()
        held.ingestForProbe(
            #"{"type":"assistant_delta","seq":\#(s4),"item":"m16","text":"……补一句。"}"#
        )
        s4 += 1
        ProbeSupport.settle(0.3)
        check("同一条回复在长也算落下（条数 \(held.unseen.count)，growing=\(held.unseen.growing)）",
              held.unseen.count == 0 && held.unseen.growing)

        let heldBottom = (heldScroller.documentView?.frame.height ?? 0) - heldScroller.contentView.bounds.height
        print("TRACE return before target=\(heldBottom) bounds=\(heldScroller.contentView.bounds) document=\(heldScroller.contentView.documentRect) tail=\(String(describing: ProbeSupport.transcriptEndY(in: heldScroller, edge: heldLayout.bottomEdge)))")
        TranscriptScrollProbe.userScroll(heldScroller, to: heldBottom)
        print("TRACE return input bounds=\(heldScroller.contentView.bounds) document=\(heldScroller.contentView.documentRect) tail=\(String(describing: ProbeSupport.transcriptEndY(in: heldScroller, edge: heldLayout.bottomEdge))) offset=\(String(describing: held.scrollOffset)) machine=\(held.scrollSession.machine)")
        ProbeSupport.settle(0.4)
        if held.unseen.any || held.scrollOffset != nil {
            print("TRACE manual return gap=\(label(tailGap(heldScroller, heldLayout))) bounds=\(heldScroller.contentView.bounds) document=\(heldScroller.contentView.documentRect) machine=\(held.scrollSession.machine) offset=\(String(describing: held.scrollOffset)) anchor=\(String(describing: held.viewportAnchor))")
        }
        check("人自己滚回底，提示谢幕", !held.unseen.any)
        check("人自己滚回底，落点跟着清掉", held.scrollOffset == nil)

        held.ingestForProbe(#"{"type":"user_message","seq":\#(s4),"text":"最后一件事。"}"#)
        s4 += 1
        held.ingestForProbe(
            #"{"type":"assistant_delta","seq":\#(s4),"item":"m17","text":"好的，这一段是回到底之后才来的，它该自己跟上来。"}"#
        )
        let followedID = held.rows.last?.id
        let followed = ProbeSupport.waitFor(timeout: 2) {
            let displayed: Bool
            if let text = heldScroller.documentView as? NSTextView {
                displayed = text.string.contains("这一段是回到底之后才来的，它该自己跟上来。")
            } else {
                displayed = followedID.flatMap { heldLayout.history.clipY(for: $0) } != nil
            }
            return displayed && follows(heldScroller, heldLayout)
        }
        check("回到底之后，新消息照常跟着滚（实际离底 \(label(tailGap(heldScroller, heldLayout))) 点）", followed)

        //
        //
        window.contentView = NSHostingView(rootView: Color.clear.frame(width: size.width, height: size.height))
        ProbeSupport.settle(0.3)

        let fresh = AgentStreamModel(probeSessionID: "panestate-appear")
        fresh.ingestForProbe(
            #"{"type":"session_started","seq":1,"agent":"claude","cwd":"/w","capabilities":["prompt","cancel"]}"#
        )
        fresh.ingestForProbe(#"{"type":"configuration_applied","seq":2,"model":"claude-opus-5"}"#)
        var s5 = 3
        for i in 0..<30 {
            fresh.ingestForProbe(#"{"type":"user_message","seq":\#(s5),"text":"第 \#(i) 件事：把这一段改掉。"}"#)
            s5 += 1
            fresh.ingestForProbe(
                #"{"type":"assistant_delta","seq":\#(s5),"item":"m\#(i)","text":"好的，第 \#(i) 段的改法是先看现在怎么写的，再动手。这一句故意写长一点，好让这段对话滚得起来。"}"#
            )
            s5 += 1
        }
        let appearLayout = AgentTranscriptLayout()
        let appear = NSHostingView(rootView: AgentStreamView(model: fresh, layout: appearLayout))
        appear.frame = NSRect(origin: .zero, size: size)
        window.contentView = appear
        var samples: [CGFloat] = []
        let deadline = Date().addingTimeInterval(0.6)
        while Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.016))
            guard let s = anyTranscriptScroller(in: appear) else { continue }
            samples.append(s.contentView.bounds.origin.y)
        }
        let rest = samples.max() ?? 0
        let midway = Set(samples.filter { $0 > 1 && $0 < rest - 1 }.map { Int($0 / 10) })
        if ProcessInfo.processInfo.environment["TEXO_PANE_DEBUG"] != nil {
            print("  [appear] 位置序列：" + samples.prefix(30).map { String(Int($0)) }.joined(separator: " → "))
        }
        print("  · 贴底的会话摆出来：中途停过 \(midway.count) 个位置（采样 \(samples.count) 次）")
        check("摆出来最后停在底部（实际末尾）", anyTranscriptScroller(in: appear).map { follows($0, appearLayout) } ?? false)

        window.contentView = NSHostingView(rootView: Color.clear.frame(width: size.width, height: size.height))
        ProbeSupport.settle(0.3)
        let parkedAt = (rest / 2).rounded()
        fresh.park(at: parkedAt)
        let back2 = NSHostingView(rootView: AgentStreamView(model: fresh))
        back2.frame = NSRect(origin: .zero, size: size)
        window.contentView = back2
        var samples2: [CGFloat] = []
        let deadline2 = Date().addingTimeInterval(0.6)
        while Date() < deadline2 {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.016))
            guard let s = anyTranscriptScroller(in: back2) else { continue }
            samples2.append(s.contentView.bounds.origin.y)
        }
        if ProcessInfo.processInfo.environment["TEXO_PANE_DEBUG"] != nil {
            print("  [appear·有落点] 全序列：" + samples2.map { String(Int($0)) }.joined(separator: " → "))
        }
        let atBottomSamples = samples2.filter { $0 > parkedAt + 100 }.count
        print("  · 有落点的切回来：在底部待了 \(atBottomSamples) 帧才跳回落点")
        check("有落点的切回来，最后停在落点上（停在 \(Int(samples2.last ?? -1))，落点 \(Int(parkedAt))）",
              abs((samples2.last ?? -1) - parkedAt) < 8)

        //
        //
        window.contentView = NSHostingView(rootView: Color.clear.frame(width: size.width, height: size.height))
        ProbeSupport.settle(0.3)

        let quiet = AgentStreamModel(probeSessionID: "panestate-quiet")
        quiet.ingestForProbe(
            #"{"type":"session_started","seq":1,"agent":"claude","cwd":"/w","capabilities":["prompt","cancel"]}"#
        )
        quiet.ingestForProbe(#"{"type":"configuration_applied","seq":2,"model":"claude-opus-5"}"#)
        var s6 = 3
        for i in 0..<14 {
            quiet.ingestForProbe(#"{"type":"user_message","seq":\#(s6),"text":"第 \#(i) 件事：把这一段改掉。"}"#)
            s6 += 1
            quiet.ingestForProbe(
                #"{"type":"assistant_delta","seq":\#(s6),"item":"m\#(i)","text":"好的，第 \#(i) 段的改法是先看现在怎么写的，再动手。这一句故意写长一点，好让这段对话滚得起来。"}"#
            )
            s6 += 1
        }

        let quietLayout = AgentTranscriptLayout()
        let quietPane = NSHostingView(rootView: AgentStreamView(model: quiet, layout: quietLayout))
        quietPane.frame = NSRect(origin: .zero, size: size)
        window.contentView = quietPane
        ProbeSupport.settle(0.8)
        guard let quietScroller = anyTranscriptScroller(in: quietPane) else {
            print("✗ 找不到对话那只 NSScrollView")
            return false
        }
        func quietTailGap() -> CGFloat? {
            ProbeSupport.transcriptEndY(in: quietScroller, edge: quietLayout.bottomEdge)
                .map { $0 - quietScroller.contentView.bounds.maxY }
        }
        let quietReach =
            (quietScroller.documentView?.frame.height ?? 0) - quietScroller.contentView.bounds.height
        guard quietReach > 200 else {
            print("  （这段对话才 \(quietReach) 点的富余，滚不动，第 6 段什么都没验到）")
            return false
        }
        check("贴着底时不摆按钮", !quiet.awayFromBottom)

        TranscriptScrollProbe.userScroll(quietScroller, to: (quietReach / 2).rounded())
        ProbeSupport.settle(0.4)
        check("人翻上去了就摆按钮（落点 \(quiet.scrollOffset.map { String(Int($0)) } ?? "nil")）",
              quiet.awayFromBottom && quiet.scrollOffset != nil)
        check("底下并没有落下的东西（所以从前这儿什么按钮都没有）", !quiet.unseen.any)

        if let rep = quietPane.bitmapImageRepForCachingDisplay(in: quietPane.bounds) {
            quietPane.cacheDisplay(in: quietPane.bounds, to: rep)
            if let data = rep.representation(using: .png, properties: [:]) {
                let path = ProcessInfo.processInfo.environment["TEXO_JUMP_SHOT"]
                    ?? "/tmp/texo-jumpbottom.png"
                try? data.write(to: URL(fileURLWithPath: path))
                print("  那颗按钮画在 \(path)")
            }
        }

        quiet.jumpToBottom()
        let jumped = ProbeSupport.waitFor(timeout: 2) {
            quietTailGap().map { $0 <= 2 } ?? false
        }
        check("按一下回到底部（实际末尾离视口底 \(quietTailGap().map { String(Int($0)) } ?? "未测量") 点）",
              jumped)
        check("回到底之后按钮自己收起来", !quiet.awayFromBottom && quiet.scrollOffset == nil)

        quiet.ingestForProbe(#"{"type":"user_message","seq":\#(s6),"text":"回到底之后又说了一句。"}"#)
        s6 += 1
        quiet.ingestForProbe(
            #"{"type":"assistant_delta","seq":\#(s6),"item":"m99","text":"好的，这一段是按过「回到底部」之后才来的，它该自己跟上来。"}"#
        )
        let latestID = quiet.rows.last?.id
        let stillFollows = ProbeSupport.waitFor(timeout: 2) {
            let displayed: Bool
            if let text = quietScroller.documentView as? NSTextView {
                displayed = text.string.contains("它该自己跟上来。")
            } else {
                displayed = latestID.flatMap { quietLayout.history.clipY(for: $0) } != nil
            }
            return displayed && (quietTailGap().map { $0 <= 2 } ?? false)
        }
        check("按过之后，新消息照常跟着滚", stillFollows)

        //
        window.contentView = NSHostingView(rootView: Color.clear.frame(width: size.width, height: size.height))
        ProbeSupport.settle(0.3)

        let flowing = AgentStreamModel(probeSessionID: "panestate-flowing")
        flowing.ingestForProbe(
            #"{"type":"session_started","seq":1,"agent":"claude","cwd":"/w","capabilities":["prompt","cancel"]}"#
        )
        flowing.ingestForProbe(#"{"type":"configuration_applied","seq":2,"model":"claude-opus-5"}"#)
        var s7 = 3
        for i in 0..<14 {
            flowing.ingestForProbe(#"{"type":"user_message","seq":\#(s7),"text":"第 \#(i) 件事：把这一段改掉。"}"#)
            s7 += 1
            flowing.ingestForProbe(
                #"{"type":"assistant_delta","seq":\#(s7),"item":"m\#(i)","text":"好的，第 \#(i) 段的改法是先看现在怎么写的，再动手。这一句故意写长一点，好让这段对话滚得起来。"}"#
            )
            s7 += 1
        }
        flowing.ingestForProbe(#"{"type":"user_message","seq":\#(s7),"text":"再写一大段。"}"#)
        s7 += 1

        let flowLayout = AgentTranscriptLayout()
        let flowPane = NSHostingView(rootView: AgentStreamView(model: flowing, layout: flowLayout))
        flowPane.frame = NSRect(origin: .zero, size: size)
        window.contentView = flowPane
        ProbeSupport.settle(0.8)
        guard let flowScroller = anyTranscriptScroller(in: flowPane) else {
            print("✗ 找不到对话那只 NSScrollView")
            return false
        }
        func drip(_ n: Int) {
            for _ in 0..<n {
                flowing.ingestForProbe(
                    #"{"type":"assistant_delta","seq":\#(s7),"item":"long","text":"这一句是在吐字当中陆续到的，"}"#
                )
                s7 += 1
                ProbeSupport.settle(0.05)
            }
        }
        drip(10)
        let flowDoc = flowScroller.documentView?.frame.height ?? 0
        print("TRACE state flowing actualGap=\(ProbeSupport.transcriptEndY(in: flowScroller, edge: flowLayout.bottomEdge).map { $0 - flowScroller.contentView.bounds.maxY } as Any), latest=\(flowing.rows.last.flatMap { flowLayout.history.viewportOffset(for: $0.id) } as Any)")
        check("吐字时贴着底跟着走（实际离底 \(label(tailGap(flowScroller, flowLayout))) 点）", follows(flowScroller, flowLayout) && flowing.scrollOffset == nil)

        let flowReach = flowDoc - flowScroller.contentView.bounds.height
        TranscriptScrollProbe.userScroll(flowScroller, to: (flowReach / 2).rounded())
        let flowParked = flowScroller.contentView.bounds.origin.y
        let flowAnchor = flowLayout.history.controller?.captureAnchor()
        drip(20)
        ProbeSupport.settle(0.5)
        check("吐字当中翻上去，落点记下了（\(flowing.scrollOffset.map { String(Int($0)) } ?? "nil")）",
              flowing.scrollOffset != nil)
        check("吐字当中翻上去，没被拽回底（停在 \(Int(flowScroller.contentView.bounds.origin.y))，人翻到 \(Int(flowParked))）",
              flowAnchor.flatMap { anchor in
                  flowLayout.history.controller?.anchorY(anchor).map { abs($0 - flowScroller.contentView.bounds.minY - anchor.offset) < 2 }
              } == true && flowing.awayFromBottom)
        check("吐字当中翻上去，底下提示有新内容", flowing.unseen.any && flowing.awayFromBottom)

        flowing.jumpToBottom()
        _ = ProbeSupport.waitFor(timeout: 2) { follows(flowScroller, flowLayout) }
        drip(10)
        ProbeSupport.settle(0.5)
        print("TRACE state resumed actualGap=\(tailGap(flowScroller, flowLayout) as Any)")
        check("回到底之后接着吐字，照常跟着走（实际离底 \(label(tailGap(flowScroller, flowLayout))) 点）", follows(flowScroller, flowLayout) && flowing.scrollOffset == nil)

        return ok
    }

    /// Run with `TEXO_PROBE=panetail`.
    ///
    ///
    ///
    @MainActor
    static func liveRowCheck() -> Bool {
        var ok = true
        func check(_ name: String, _ condition: Bool) {
            print(condition ? "✓ \(name)" : "✗ \(name)")
            ok = ok && condition
        }

        let size = NSSize(width: 860, height: 620)
        let window = StateWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: size.width, height: size.height),
            styleMask: [.titled], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }

        let model = AgentStreamModel(probeSessionID: "panetail")
        model.ingestForProbe(
            #"{"type":"session_started","seq":1,"agent":"claude","cwd":"/w","capabilities":["prompt","cancel"]}"#
        )
        model.ingestForProbe(#"{"type":"configuration_applied","seq":2,"model":"claude-opus-5"}"#)
        var seq = 3
        for i in 0..<14 {
            model.ingestForProbe(#"{"type":"user_message","seq":\#(seq),"text":"第 \#(i) 件事：把这一段改掉。"}"#)
            seq += 1
            model.ingestForProbe(
                #"{"type":"assistant_delta","seq":\#(seq),"item":"m\#(i)","text":"好的，第 \#(i) 段的改法是先看现在怎么写的，再动手。这一句故意写长一点，好让这段对话滚得起来。"}"#
            )
            seq += 1
        }

        let layout = AgentTranscriptLayout()
        let pane = NSHostingView(rootView: AgentStreamView(model: model, layout: layout))
        pane.frame = NSRect(origin: .zero, size: size)
        window.contentView = pane
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        let outside = NSScreen.screens.allSatisfy { !window.frame.intersects($0.frame) }
        check("活动行检查窗口保持在屏外", outside)
        guard outside else { return false }
        window.orderFront(nil)
        ProbeSupport.settle(1.0)

        guard let scroller = anyTranscriptScroller(in: pane) else {
            print("✗ 找不到对话那只 NSScrollView —— SwiftUI 换实现了？")
            return false
        }
        func gap() -> CGFloat? {
            ProbeSupport.transcriptEndY(in: scroller, edge: layout.bottomEdge).map { $0 - scroller.contentView.bounds.maxY }
        }
        func gapLabel() -> String { gap().map { String(format: "%.1f", $0) } ?? "未测量" }
        func follows() -> Bool { gap().map { abs($0) < 2 } ?? false }
        guard (scroller.documentView?.frame.height ?? 0) - scroller.contentView.bounds.height > 200 else {
            print("  （这段对话才 \(Int((scroller.documentView?.frame.height ?? 0) - scroller.contentView.bounds.height)) 点的富余，滚不动，这一趟什么都没验到）")
            return false
        }
        check("摆出来先落在底部（离底 \(gapLabel()) 点）", follows())

        let docBefore = scroller.documentView?.frame.height ?? 0
        model.ingestForProbe(#"{"type":"turn_started","seq":\#(seq)}"#)
        seq += 1
        var waited = 0
        let limit = Date().addingTimeInterval(0.8)
        while Date() < limit, (scroller.documentView?.frame.height ?? 0) <= docBefore + 1 {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.016))
            waited += 1
        }
        let grew = waited
        while Date() < limit, !follows() {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.016))
            waited += 1
        }
        print("  （开始思考后 \(grew * 16) 毫秒那一行长出来、\(waited * 16) 毫秒它进视口）")
        ProbeSupport.settle(0.6)
        check("忙碌态起来了（showsLiveActivity=\(model.showsLiveActivity)）", model.showsLiveActivity)
        let docAfter = scroller.documentView?.frame.height ?? 0
        check("那一行真把文档撑高了（\(Int(docBefore)) → \(Int(docAfter))）", docAfter > docBefore + 1)
        check("开始思考之后，那一行自己进了视口（离底 \(gapLabel()) 点）", follows())

        model.ingestForProbe(#"{"type":"turn_completed","seq":\#(seq)}"#)
        seq += 1
        ProbeSupport.settle(0.5)
        check("收掉之后仍在底部（离底 \(gapLabel()) 点）", follows())

        let reach = (scroller.documentView?.frame.height ?? 0) - scroller.contentView.bounds.height
        guard reach > 200 else {
            print("  （这一轮之后滚不动了，后半段没验到）")
            return false
        }
        let parkedTarget = (reach / 2).rounded()
        TranscriptScrollProbe.userScroll(scroller, to: parkedTarget)
        let targetAnchor = layout.history.controller?.captureAnchor()
        var samples: [Int] = []
        var lastTicket = model.jumpTicket
        let until = Date().addingTimeInterval(0.6)
        while Date() < until {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.016))
            if model.jumpTicket != lastTicket {
                print("  [护栏] 第 \(samples.count) 个采样时 ticket 变成 \(model.jumpTicket)")
                lastTicket = model.jumpTicket
            }
            samples.append(Int(scroller.contentView.bounds.origin.y))
        }
        ProbeSupport.settle(0.2)
        let parked = scroller.contentView.bounds.origin.y
        print("  [护栏] 翻上去之后的偏移序列：" + samples.map(String.init).joined(separator: " → "))
        check("人翻上去了（落点 \(model.scrollOffset.map { String(Int($0)) } ?? "nil")）",
              model.scrollOffset != nil)
        print("  [护栏] 翻上去：clip=\(Int(scroller.contentView.bounds.origin.y))"
            + " 落点=\(model.scrollOffset.map { String(Int($0)) } ?? "nil")"
            + " jump=\(model.jumpTicket) doc=\(Int(scroller.documentView?.frame.height ?? 0))")
        model.ingestForProbe(#"{"type":"turn_started","seq":\#(seq)}"#)
        seq += 1
        ProbeSupport.settle(0.8)
        print("  [护栏] 那一行冒出来之后：clip=\(Int(scroller.contentView.bounds.origin.y))"
            + " 落点=\(model.scrollOffset.map { String(Int($0)) } ?? "nil")"
            + " jump=\(model.jumpTicket) doc=\(Int(scroller.documentView?.frame.height ?? 0))")
        let resting = scroller.contentView.bounds.origin.y
        // Row-height refinement can change absolute document coordinates.
        // Verify the message captured at the input, not a later self-sample.
        check("人翻在上面时那一行冒出来，画面没被拽走（停在 \(Int(resting))，人翻到的是 \(Int(parkedTarget))）",
              targetAnchor.flatMap { anchor in
                  layout.history.controller?.anchorY(anchor).map { abs($0 - scroller.contentView.bounds.minY - anchor.offset) < 2 }
              } == true && abs(resting - parked) < 3 && model.awayFromBottom)
        check("落点还留着，底下照旧摆「回到底部」", model.scrollOffset != nil && model.awayFromBottom)

        model.jumpToBottom()
        _ = ProbeSupport.waitFor(timeout: 2) { follows() }
        if let rep = pane.bitmapImageRepForCachingDisplay(in: pane.bounds) {
            pane.cacheDisplay(in: pane.bounds, to: rep)
            if let data = rep.representation(using: .png, properties: [:]) {
                let path = ProcessInfo.processInfo.environment["TEXO_SHOT"] ?? "/tmp/texo-panetail.png"
                try? data.write(to: URL(fileURLWithPath: path))
                print("  这一版面板画在 \(path)")
            }
        }

        window.contentView = NSHostingView(rootView: Color.clear.frame(width: size.width, height: size.height))
        ProbeSupport.settle(0.3)
        let busy = AgentStreamModel(probeSessionID: "panetail-busy")
        busy.ingestForProbe(
            #"{"type":"session_started","seq":1,"agent":"claude","cwd":"/w","capabilities":["prompt","cancel"]}"#
        )
        busy.ingestForProbe(#"{"type":"configuration_applied","seq":2,"model":"claude-opus-5"}"#)
        var busySeq = 3
        for i in 0..<14 {
            busy.ingestForProbe(#"{"type":"user_message","seq":\#(busySeq),"text":"第 \#(i) 件事：把这一段改掉。"}"#)
            busySeq += 1
            busy.ingestForProbe(
                #"{"type":"assistant_delta","seq":\#(busySeq),"item":"m\#(i)","text":"好的，第 \#(i) 段的改法是先看现在怎么写的，再动手。这一句故意写长一点，好让这段对话滚得起来。"}"#
            )
            busySeq += 1
        }
        busy.ingestForProbe(#"{"type":"turn_started","seq":\#(busySeq)}"#)
        let busyLayout = AgentTranscriptLayout()
        let busyPane = NSHostingView(rootView: AgentStreamView(model: busy, layout: busyLayout))
        busyPane.frame = NSRect(origin: .zero, size: size)
        window.contentView = busyPane
        ProbeSupport.settle(1.0)
        guard let busyScroller = anyTranscriptScroller(in: busyPane) else {
            print("✗ 找不到对话那只 NSScrollView —— SwiftUI 换实现了？")
            return false
        }
        let busyGap = ProbeSupport.transcriptEndY(in: busyScroller, edge: busyLayout.bottomEdge).map { $0 - busyScroller.contentView.bounds.maxY }
        check("摆出来时它已经在思考：那一行也在视口里（离底 \(busyGap.map { String(format: "%.1f", $0) } ?? "未测量") 点）", busyGap.map { abs($0) < 2 } ?? false)

        return ok
    }

    @MainActor
    static func reasoningEffortCheck() -> Bool {
        let model = AgentStreamModel(probeSessionID: "texo-agent-effort")
        defer { model.detach() }
        var ok = true
        var seq = 0
        func feed(_ type: String, _ fields: [String: Any] = [:]) {
            seq += 1
            var event = fields; event["type"] = type; event["seq"] = seq
            model.ingestForProbe(String(decoding: try! JSONSerialization.data(withJSONObject: event), as: UTF8.self))
        }
        func check(_ name: String, _ value: Bool) {
            print(value ? "✓ \(name)" : "✗ \(name)"); ok = ok && value
        }
        feed("session_started", ["agent":"texo-agent", "capabilities":["model_select", "model_select_next_turn", "effort_select_next_turn", "permission_mode"]])
        feed("configuration_applied")
        feed("model_catalog", ["models":[
            ["id":"deepseek-flash", "efforts":["default", "none", "low", "high", "max"], "default_effort":"high"],
            ["id":"glm-5.3-flash", "efforts":["default", "low", "high", "max"], "default_effort":"max"],
            ["id":"unknown", "efforts":[]]
        ]])
        feed("model_selected", ["model":"deepseek-flash", "effort":"default"])
        func chip(_ label: String) -> String { L10n.tr("Thinking %@", L10n.tr(label)) }
        check("DeepSeek 默认解析为 high，chip 不显示默认", model.displayedEffort == "high" && model.effortChipTitle == chip("High"))
        let menu = AgentNativeMenus.effortMenu(for: model)
        check("DeepSeek 菜单只有关闭思考和三个实际档位",
              menu.items.filter { !$0.isSectionHeader }.map(\.title).filter { !$0.isEmpty } ==
              [L10n.tr("This session only · takes effect next turn"), L10n.tr("Turn Off Thinking") + " none",
               L10n.tr("Low"), L10n.tr("High"), L10n.tr("Max")])
        let high = menu.items.first { $0.title == L10n.tr("High") }
        check("选中档位打勾，菜单项绑定切换回调", high?.action != nil && high?.target != nil &&
              (high?.image != nil || high?.state == .on))
        ok = snapshot(model, defaultPath: "/tmp/texo-agent-effort.png") && ok
        feed("turn_started")
        check("执行中声明下一轮切换", model.panelCapabilities.timing(for: .effort) == .nextTurn)
        feed("model_selected", ["model":"deepseek-flash", "effort":"low"])
        check("更新选择保留运行状态", model.busy && model.selectedEffort == "low" && model.displayedEffort == "low" && model.effortChipTitle == chip("Low"))
        check("流式更新不会修改已打开的菜单快照", high?.image != nil || high?.state == .on)
        feed("model_selection_error", ["message":"不支持此档位"])
        check("失败不改选中值或结束任务", model.selectedEffort == "low" && model.busy)
        feed("model_selected", ["model":"glm-5.3-flash", "effort":"default"])
        check("切换 GLM 后不出现关闭选项", model.effortMenuLevels == ["low", "high", "max"])
        check("GLM 默认直接选中 max", model.displayedEffort == "max" && model.effortChipTitle == chip("Max"))
        let glmMenu = AgentNativeMenus.effortMenu(for: model)
        let maximum = glmMenu.items.first { $0.title == L10n.tr("Max") }
        check("GLM 实际档位在原生菜单打勾", maximum?.image != nil || maximum?.state == .on)
        if let cached = try? model.cachedPanelForProbe() {
            let restored = AgentStreamModel(probeSessionID: "texo-agent-effort-restored")
            defer { restored.detach() }
            try? restored.restorePanelForProbe(cached)
            check("缓存恢复模型、档位及目录", restored.selectedEffort == "default" && restored.selectedModel == "glm-5.3-flash" && restored.models == model.models && restored.displayedEffort == "max")
        } else { check("面板可缓存", false) }
        feed("turn_completed")
        feed("model_selected", ["model":"deepseek-flash", "effort":"high"])
        feed("model_selected", ["model":"unknown", "effort":"default"])
        check("未知模型隐藏强度菜单", model.effortsForSelectedModel.isEmpty)
        check("未知默认值不冒充其他模型档位", model.displayedEffort == nil)
        feed("model_catalog", ["models":[["id":"deepseek-flash", "efforts":["default", "low", "high"]]]])
        feed("model_selected", ["model":"deepseek-flash", "effort":"default"])
        check("旧目录缺默认值不猜测，也不显示默认选项", model.displayedEffort == nil && model.effortChipTitle == chip("Not Set") && model.effortMenuLevels == ["low", "high"])
        feed("model_catalog", ["models":[["id":"deepseek-flash", "efforts":["default", "low", "high"], "default_effort":"max"]]])
        check("目录默认值必须属于支持档位", model.displayedEffort == nil)
        feed("model_selected", ["model":"deepseek-flash", "effort":"none"])
        check("关闭思考直接显示 none 的含义", model.effortChipTitle == chip("Turn Off Thinking"))
        check("关闭选项的本地化键", AgentPresentation.effortLabel("none") == "Turn Off Thinking")
        return ok
    }

    /// Exercise the native thinking menu, its command and its confirmed selection.
    @MainActor
    static func minimaxThinkingCheck() -> Bool {
        final class Wire: AgentPanelConnection, @unchecked Sendable {
            var last: [String: Any]?
            func send(_ object: [String: Any]) throws { last = object }
            func detach() {}
        }
        let wire = Wire()
        let model = AgentStreamModel(probeSessionID: "minimax-thinking", connection: wire)
        defer { model.detach() }
        model.ingestForProbe(#"{"type":"session_started","seq":1,"agent":"minimax","capabilities":["model_select","model_select_next_turn","effort_select_next_turn"]}"#)
        func apply(_ selected: String, _ seq: Int) {
            model.ingestForProbe(#"{"type":"model_catalog","seq":\#(seq),"models":[{"id":"\#(selected)","name":"M3","thinking_options":{"on":"on","off":"off"},"efforts":[]},{"id":"m4","name":"M4","efforts":["default","high"]}]}"#)
            model.ingestForProbe(#"{"type":"model_selected","seq":\#(seq+1),"model":"\#(selected)"}"#)
        }
        func checked(_ title: String) -> Bool {
            let menu = AgentNativeMenus.effortMenu(for: model)
            return menu.items.filter { $0.title == "开" || $0.title == "关" }.count == 2
                && menu.items.first { $0.title == title }?.state == .on
                && model.effortChipTitle == "思考 " + title
        }
        model.ingestForProbe(#"{"type":"configuration_applied","seq":2}"#)
        func choose(_ name: String, expected: String) -> Bool {
            let menu = AgentNativeMenus.effortMenu(for: model)
            guard let i = menu.items.firstIndex(where: { $0.title == name && $0.isEnabled }) else { return false }
            menu.performActionForItem(at: i)
            return wire.last?["type"] as? String == "select_model" && wire.last?["model"] as? String == expected && wire.last?["effort"] == nil
        }
        apply("on", 3)
        guard checked("开"), choose("关", expected: "off"), checked("开") else { return false }
        apply("off", 5)
        guard checked("关"), choose("开", expected: "on"), checked("关") else { return false }
        let cached = AgentStreamModel(probeSessionID: "minimax-thinking-restored")
        defer { cached.detach() }
        guard (try? cached.restorePanelForProbe(model.cachedPanelForProbe())) != nil,
              cached.effortChipTitle == "思考 关" else { return false }
        model.ingestForProbe(#"{"type":"model_selected","seq":7,"model":"m4"}"#)
        guard model.selectedThinkingOptions == nil, model.effortMenuLevels == ["default", "high"] else { return false }
        print("✓ MiniMax native menu: on/off commands, confirmed selection, cache restore, forced-on effort menu")
        return true
    }

    @MainActor
    static func combinedModelMenuCheck() -> Bool {
        var ok = true
        func check(_ name: String, _ condition: Bool, _ detail: @autoclosure () -> String = "") {
            let tail = condition ? "" : detail()
            print(condition ? "✓ \(name)" : "✗ \(name)" + (tail.isEmpty ? "" : " —— \(tail)"))
            ok = ok && condition
        }
        final class Wire: AgentPanelConnection, @unchecked Sendable {
            var last: [String: Any]?
            func send(_ object: [String: Any]) throws { last = object }
            func detach() {}
        }
        let wire = Wire()
        let model = AgentStreamModel(probeSessionID: "modelmenu-combined", agentTool: "codex", connection: wire)
        defer { model.detach() }
        model.ingestForProbe(#"{"type":"session_started","seq":1,"cwd":"/w","capabilities":["prompt","model_select"]}"#)
        model.ingestForProbe(#"{"type":"configuration_applied","seq":2}"#)
        model.ingestForProbe(#"{"type":"model_catalog","seq":3,"models":[{"id":"gpt-6-astra","name":"GPT-6 Astra","description":"最强","efforts":["low","medium","high","xhigh","ultra"],"default_effort":"high","images":true,"is_default":true},{"id":"gpt-6","name":"GPT-6","description":"","efforts":["low","medium","high","xhigh"],"default_effort":"medium","images":true,"is_default":false},{"id":"gpt-6-nano","name":"GPT-6 nano","description":"","efforts":[],"default_effort":null,"images":false,"is_default":false}]}"#)
        model.ingestForProbe(#"{"type":"model_selected","seq":4,"model":"gpt-6-astra","effort":"ultra"}"#)
        func rows(_ menu: NSMenu) -> [NSMenuItem] {
            menu.items.filter { $0.identifier?.rawValue.hasPrefix("agent-model-") == true }
        }
        func pick(_ menu: NSMenu, model id: String, effort: String?) -> [String: Any]? {
            wire.last = nil
            guard let row = rows(menu).first(where: { $0.identifier?.rawValue == "agent-model-\(id)" }) else { return nil }
            if let effort {
                guard let sub = row.submenu,
                      let index = sub.items.firstIndex(where: { $0.identifier?.rawValue == "agent-effort-\(id)-\(effort)" }) else { return nil }
                sub.performActionForItem(at: index)
            } else if let index = menu.items.firstIndex(of: row) {
                menu.performActionForItem(at: index)
            }
            return wire.last
        }

        let menu = AgentNativeMenus.modelAndEffortMenu(for: model)
        check("只有一段时不加段标题", !menu.items.contains(where: \.isSectionHeader))
        let titles = rows(menu).map { $0.attributedTitle?.string ?? $0.title }
        check("一行一个模型，后面写强度：当前写正在用的，别的写换过去会用的（没有这档就是它的默认档）",
              titles == ["GPT-6 Astra  " + L10n.tr("Ultra"), "GPT-6  " + L10n.tr("Medium"), "GPT-6 nano"], "\(titles)")
        check("只有当前模型打勾", rows(menu).map(\.state) == [.on, .off, .off])
        let astra = rows(menu).first?.submenu
        let astraItems = astra?.items ?? []
        check("带档位的模型挂一列它自己的强度，那一列只有一段、不加段标题",
              astraItems.count == 5 && astraItems.allSatisfy { !$0.isSectionHeader })
        check("强度子菜单里打勾的是正在用的那档", astra?.items.first { $0.state == .on }?.identifier?.rawValue == "agent-effort-gpt-6-astra-ultra")
        let gpt6Checked = rows(menu).dropFirst().first?.submenu?.items.first { $0.state == .on }?.identifier?.rawValue
        check("别的模型子菜单里打勾的是换过去会用的那档", gpt6Checked == "agent-effort-gpt-6-medium", gpt6Checked ?? "nil")
        check("不吃强度的模型没有子菜单", rows(menu).last?.submenu == nil)
        let other = pick(menu, model: "gpt-6", effort: "high")
        check("在别的模型下选一档：模型和强度一起发", other?["type"] as? String == "select_model"
              && other?["model"] as? String == "gpt-6" && other?["effort"] as? String == "high", "\(other ?? [:])")
        let same = pick(menu, model: "gpt-6-astra", effort: "low")
        check("在当前模型下选一档：只发强度", same?["model"] == nil && same?["effort"] as? String == "low", "\(same ?? [:])")
        let nano = pick(menu, model: "gpt-6-nano", effort: nil)
        check("不吃强度的模型点一下就换过去", nano?["model"] as? String == "gpt-6-nano" && nano?["effort"] == nil, "\(nano ?? [:])")

        model.ingestForProbe(#"{"type":"model_selected","seq":5,"model":"gpt-6-astra[1m]","effort":"high"}"#)
        let variant = AgentNativeMenus.modelAndEffortMenu(for: model)
        check("变体 id 认作基础模型那行", rows(variant).first?.state == .on, "\(rows(variant).map(\.state))")
        let kept = pick(variant, model: "gpt-6-astra", effort: "xhigh")
        check("变体下调强度不重发模型 id", kept?["model"] == nil && kept?["effort"] as? String == "xhigh", "\(kept ?? [:])")

        let grouped = AgentStreamModel(probeSessionID: "modelmenu-combined-grouped", connection: Wire())
        defer { grouped.detach() }
        grouped.ingestForProbe(#"{"type":"session_started","seq":1,"agent":"opencode","cwd":"/w","capabilities":["prompt","model_select"]}"#)
        grouped.ingestForProbe(#"{"type":"configuration_applied","seq":2}"#)
        grouped.ingestForProbe(#"{"type":"model_catalog","seq":3,"models":[{"id":"a/x","name":"A/X","efforts":["low","high"]},{"id":"b/y","name":"B/Y","efforts":["low","high"]}]}"#)
        grouped.ingestForProbe(#"{"type":"model_selected","seq":4,"model":"a/x","effort":"low"}"#)
        let sectioned = AgentNativeMenus.modelAndEffortMenu(for: grouped)
        check("分提供方的目录照旧上下两段", rows(sectioned).isEmpty
              && sectioned.items.filter(\.isSectionHeader).map(\.title) == ["Model", "Reasoning Effort"],
              "\(sectioned.items.map(\.title))")
        return ok
    }

    @MainActor
    static func modelMenuCheck() -> Bool {
        let combined = combinedModelMenuCheck()
        var ok = ctxConfigurationMetadataCheck() && combined
        func check(_ name: String, _ condition: Bool, _ detail: @autoclosure () -> String = "") {
            let tail = condition ? "" : detail()
            print(condition ? "✓ \(name)" : "✗ \(name)" + (tail.isEmpty ? "" : " —— \(tail)"))
            ok = ok && condition
        }
        func option(_ id: String, _ name: String, _ description: String = "") -> String {
            #"{"id":"\#(id)","name":"\#(name)","description":"\#(description)","efforts":[],"images":true,"is_default":false}"#
        }
        func snapshot(_ model: AgentStreamModel) -> NSMenu {
            AgentNativeMenus.modelMenu(for: model)
        }

        let supplierCtx = AgentStreamModel(probeSessionID: "modelmenu-texo-providers")
        supplierCtx.ingestForProbe(#"{"type":"session_started","seq":1,"agent":"texo-agent","cwd":"/w","capabilities":["prompt","model_select","configure_model","refresh_models"]}"#)
        supplierCtx.ingestForProbe(#"{"type":"configuration_applied","seq":2,"provider":"opencode-go","base_url":"https://opencode.ai/zen/go/v1","model":"kimi-k2.6","has_key":true,"ui_configuration":true,"providers":[{"provider":"opencode-go","base_url":"https://opencode.ai/zen/go/v1","model":"kimi-k2.6","has_key":true},{"provider":"qianfan-token-plan","base_url":"https://qianfan.baidubce.com/v2/tokenplan/personal","model":"glm-5.3","has_key":true},{"provider":"kimi-code","base_url":"https://api.kimi.com/coding/v1","model":"kimi-for-coding","has_key":true}]}"#)
        supplierCtx.ingestForProbe(#"{"type":"model_catalog","seq":3,"loading":false,"message":"已获取 9 个模型；选择仅影响当前会话，下一轮生效。千帆 Token Plan 官方支持列表（2026-10-14）；qianfan-code-latest 跟随千帆控制台选择。可手动填写新增模型 ID。","models":[{"id":"qianfan-code-latest"},{"id":"deepseek-v4.1-flash"}]}"#)
        let supplierMenu = snapshot(supplierCtx)
        // Measure rendered titles against the original width budget of 24 Chinese characters.
        let menuFont = NSFont.menuFont(ofSize: 0)
        func titleWidth(_ title: String) -> CGFloat {
            (title as NSString).size(withAttributes: [.font: menuFont]).width
        }
        let widthLimit = titleWidth(String(repeating: "模", count: 24))
        let widestTitle = supplierMenu.items.map { titleWidth($0.title) }.max() ?? 0
        check("长模型目录说明不会撑宽原生菜单", widestTitle <= widthLimit, "最宽的一项 \(widestTitle) 点，上限 \(widthLimit) 点")
        check("目录状态在菜单中只显示简短摘要", supplierMenu.items.contains { $0.title == "已获取 9 个模型" })
        check("完整目录说明保留在悬停提示", supplierMenu.items.first { $0.title == "已获取 9 个模型" }?.toolTip == supplierCtx.modelCatalogMessage)
        let suppliers = supplierMenu.items.first { $0.title == L10n.tr("Provider · ") + "OpenCode Go" }
        suppliers?.submenu?.update()
        check("texo 模型菜单提供供应商切换入口", suppliers != nil)
        check("保留 OpenCode、千帆与 Kimi Coding Plan 供应商", suppliers?.submenu?.items.map(\.title) == ["OpenCode Go", "Baidu Qianfan Token Plan", "Kimi Coding Plan"], "\(suppliers?.submenu?.items.map(\.title) ?? [])")
        check("供应商元数据不依赖模型 ID 前缀", supplierCtx.ctxAgentConfiguration?.providers?.count == 3)

        let both = AgentStreamModel(probeSessionID: "modelmenu-texo-go-zen")
        defer { both.detach() }
        both.ingestForProbe(#"{"type":"session_started","seq":1,"agent":"texo-agent","capabilities":["model_select","refresh_models"]}"#)
        both.ingestForProbe(#"{"type":"model_catalog","seq":2,"models":[{"id":"opencode-go/kimi-k2.6","name":"OpenCode Go/kimi-k2.6"},{"id":"opencode/big-pickle","name":"OpenCode Zen/big-pickle","description":"免费 · 可能受 OpenCode 客户端限制"},{"id":"opencode/gpt-6-luna","name":"OpenCode Zen/gpt-6-luna","description":"Zen 按量计费"},{"id":"opencode/jev-1.13-free","name":"OpenCode Zen/jev-1.13-free","description":"协议尚未适配"}]}"#)
        both.ingestForProbe(#"{"type":"model_selected","seq":3,"model":"opencode/big-pickle","effort":"default"}"#)
        let bothMenu = snapshot(both)
        let zenMenu = bothMenu.items.first { $0.title == "OpenCode Zen" }
        zenMenu?.submenu?.update()
        check("texo agent 复用 Go、Zen 二级模型菜单", bothMenu.items.contains { $0.title == "OpenCode Go" && $0.submenu != nil } && zenMenu?.submenu != nil)
        check("Zen 免费、付费和未适配模型全部保留", zenMenu?.submenu?.items.map(\.title) == ["big-pickle", "gpt-6-luna", "jev-1.13-free"])
        check("Zen 免费模型限制作为说明显示", zenMenu?.submenu?.items.first?.subtitle?.contains("客户端限制") == true)
        check("texo agent 当前 Zen 通道打勾", zenMenu?.image != nil || zenMenu?.state == .on)

        let opencode = [
            option("deepseek/deepseek-v4-pro", "DeepSeek/DeepSeek V4 Pro"),
            option("opencode-go/qwen3.8-flash", "OpenCode Go/Qwen3.8 Flash"),
            option("opencode-go/kimi-k3", "OpenCode Go/Kimi K3"),
            option("opencode/claude-opus-5-5", "OpenCode Zen/Claude Opus 5.5"),
            option("volcengine-plan/doubao", "Volcano Engine/Doubao Seed"),
            option("deepseek/deepseek-flash", "DeepSeek/DeepSeek V4.1 Flash"),
        ].joined(separator: ",")
        let oc = AgentStreamModel(probeSessionID: "modelmenu-opencode")
        oc.ingestForProbe(#"{"type":"session_started","seq":1,"agent":"opencode","cwd":"/w","capabilities":["prompt","model_select"]}"#)
        oc.ingestForProbe(#"{"type":"model_catalog","seq":2,"models":[\#(opencode)]}"#)
        oc.ingestForProbe(#"{"type":"model_selected","seq":3,"model":"opencode-go/kimi-k3","effort":null}"#)

        let groups = PanelModelGroup.groups(oc.models) ?? []
        check("按 id 前缀分成四家，次序照第一次出现",
              groups.map(\.id) == ["deepseek", "opencode-go", "opencode", "volcengine-plan"], "\(groups.map(\.id))")
        check("提供方名取名字里 / 前那段",
              groups.map(\.name) == ["DeepSeek", "OpenCode Go", "OpenCode Zen", "Volcano Engine"], "\(groups.map(\.name))")
        check("隔开出现的同一家也归到一起", groups.first?.models.map(\.id) == ["deepseek/deepseek-v4-pro", "deepseek/deepseek-flash"])

        let menu = snapshot(oc)
        check("顶层只剩四项", menu.items.count == 4, "\(menu.items.map(\.title))")
        check("每一项都是二级菜单", menu.items.allSatisfy { $0.submenu != nil })
        let go = menu.items.first { $0.title == "OpenCode Go" }
        check("子菜单里只写模型名", go?.submenu?.items.map(\.title) == ["Qwen3.8 Flash", "Kimi K3"],
              "\(go?.submenu?.items.map(\.title) ?? [])")
        check("当前模型所在那一家打勾", go?.image != nil || go?.state == .on)
        check("别家不打勾", menu.items.filter { $0 !== go }.allSatisfy { $0.image == nil && $0.state == .off })
        let kimi = go?.submenu?.items.last
        check("当前模型那行打勾", kimi?.image != nil || kimi?.state == .on)
        check("叶子项接着原生菜单的回调", kimi?.action != nil && kimi?.target != nil)

        let heldSubmenu = go?.submenu
        oc.ingestForProbe(#"{"type":"model_selected","seq":4,"model":"deepseek/deepseek-flash","effort":null}"#)
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.2))
        check("publish 之后快照上的子菜单还是那一只、项还在",
              go?.submenu === heldSubmenu && go?.submenu?.items.count == 2)

        let claude = AgentStreamModel(probeSessionID: "modelmenu-claude")
        claude.ingestForProbe(#"{"type":"session_started","seq":1,"agent":"claude","cwd":"/w","capabilities":["prompt","model_select"]}"#)
        claude.ingestForProbe(#"{"type":"model_catalog","seq":2,"models":[\#(option("claude-opus-5", "Claude Opus 5", "日常写代码够用")),\#(option("claude-sonnet-5", "Claude Sonnet 5", "快、便宜"))]}"#)
        claude.ingestForProbe(#"{"type":"model_selected","seq":3,"model":"claude-sonnet-5","effort":null}"#)
        check("不带前缀的目录不分组", PanelModelGroup.groups(claude.models) == nil)
        let flat = snapshot(claude)
        check("平铺两项、没有子菜单",
              flat.items.map(\.title) == ["Claude Opus 5", "Claude Sonnet 5"] && flat.items.allSatisfy { $0.submenu == nil },
              "\(flat.items.map(\.title))")
        check("说明抄到了快照的副标题上", flat.items.first?.subtitle == "日常写代码够用", flat.items.first?.subtitle ?? "nil")
        check("平铺时当前模型打勾", flat.items.last?.image != nil || flat.items.last?.state == .on)

        let single = [
            PanelModelOption(id: "p/a", name: "P/A", description: "", efforts: [], defaultEffort: nil, images: true, isDefault: false),
            PanelModelOption(id: "p/b", name: "P/B", description: "", efforts: [], defaultEffort: nil, images: true, isDefault: false),
        ]
        check("只有一家不分组", PanelModelGroup.groups(single) == nil)
        let ctx = AgentStreamModel(probeSessionID: "modelmenu-ctx")
        defer { ctx.detach() }
        ctx.ingestForProbe(#"{"type":"session_started","seq":1,"agent":"texo-agent","capabilities":["model_select","refresh_models"]}"#)
        ctx.ingestForProbe(#"{"type":"configuration_applied","seq":2,"model":"kimi-k2.6"}"#)
        ctx.ingestForProbe(#"{"type":"model_catalog","seq":3,"loading":false,"message":"已获取 2 个模型","models":[{"id":"kimi-k2.6"},{"id":"minimax-m2.5"}]}"#)
        ctx.ingestForProbe(#"{"type":"model_selected","seq":4,"model":"minimax-m2.5"}"#)
        let ctxMenu = snapshot(ctx)
        check("texo 菜单含会话范围提示和刷新入口", ctxMenu.items.contains { $0.title == L10n.tr("This session only · takes effect next turn") }
              && ctxMenu.items.contains { $0.title == L10n.tr("Refresh Available Models") })
        let selected = ctxMenu.items.first { $0.title == "minimax-m2.5" }
        check("texo 模型项有点击回调并标记当前选择", selected?.action != nil && selected?.target != nil
              && (selected?.image != nil || selected?.state == .on))
        ctx.ingestForProbe(#"{"type":"turn_started","seq":5}"#)
        ctx.ingestForProbe(#"{"type":"model_selection_error","seq":6,"message":"未知模型"}"#)
        check("切换错误不清掉运行状态或当前选择", ctx.busy && ctx.selectedModel == "minimax-m2.5" && ctx.configurationReady)
        ctx.ingestForProbe(#"{"type":"model_catalog","seq":8,"loading":false,"message":"获取失败，可重试","models":[{"id":"kimi-k2.6"},{"id":"minimax-m2.5"}]}"#)
        ctx.ingestForProbe(#"{"type":"model_catalog","seq":7,"loading":true,"message":"过期状态","models":[]}"#)
        check("目录状态不会被旧回放覆盖", !ctx.modelCatalogLoading && ctx.models.count == 2 && ctx.modelCatalogMessage == "获取失败，可重试")
        if let data = try? ctx.cachedPanelForProbe() {
            let restored = AgentStreamModel(probeSessionID: "modelmenu-texo-restored")
            defer { restored.detach() }
            try? restored.restorePanelForProbe(data)
            check("面板缓存保留目录、刷新能力与当前选择", restored.supportsModelRefresh && restored.models == ctx.models
                  && restored.modelCatalogMessage == ctx.modelCatalogMessage && restored.selectedModel == ctx.selectedModel)
        } else { check("面板缓存可编码", false) }
        let globalReviewInfo = CtxAgentConfigurationInfo(event: ["provider":"kimi-code", "model":"k3.1-pro",
            "default_permission_review":["provider":"opencode-go", "base_url":"https://opencode.ai/zen/go/v1",
                "model":"deepseek-v4.1-flash", "filter_tokens":2048, "review_tokens":2048, "timeout_seconds":20]])
        check("新版执行端声明全局审批默认", globalReviewInfo.supportsGlobalPermissionReview == true
              && globalReviewInfo.defaultPermissionReview?.model == "deepseek-v4.1-flash")
        if let data = try? JSONEncoder().encode(globalReviewInfo),
           var legacy = (try? JSONSerialization.jsonObject(with: data)) as? [String:Any] {
            legacy.removeValue(forKey: "supportsGlobalPermissionReview")
            legacy.removeValue(forKey: "defaultPermissionReview")
            legacy.removeValue(forKey: "globalPermissionReview")
            let restored = (try? JSONSerialization.data(withJSONObject: legacy))
                .flatMap { try? JSONDecoder().decode(CtxAgentConfigurationInfo.self, from: $0) }
            check("旧面板配置缺少全局字段时仍可读取", restored != nil && restored?.supportsGlobalPermissionReview != true)
        } else { check("全局配置元数据可编码", false) }
        if let path = ProcessInfo.processInfo.environment["TEXO_REVIEW_SHOT"] {
            let view = NSHostingView(rootView: CtxAgentAutoReviewSection(defaults: .constant(.init()), supplier: .constant(.init()),
                groups: [], currentProvider: "qianfan-token-plan", currentModel: "qianfan-code-latest", refresh: {})
                .padding(20).frame(width: 560).fixedSize(horizontal: false, vertical: true)
                .background(Color(nsColor: .windowBackgroundColor)).preferredColorScheme(.dark))
            view.frame = NSRect(origin: .zero, size: view.fittingSize)
            let window = ProbeSupport.OffscreenWindow(contentRect: NSRect(x: -10000, y: -10000, width: view.frame.width,
                height: view.frame.height), styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = view
            window.orderFront(nil)
            view.layoutSubtreeIfNeeded()
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.2))
            check("Auto 审核默认仅一个模型入口，例外和参数保持折叠", view.frame.height < 260)
            shoot(view, to: path, what: "Auto 审核默认界面")
            window.orderOut(nil)
        }
        return ok
    }

    @MainActor
    static func fileCheck() -> Bool {
        let root = ProbeSupport.claimProbeRoot("agentfiles")
        defer { ProbeSupport.releaseProbeRoot(root) }
        var ok = true
        func check(_ name: String, _ condition: Bool) {
            print(condition ? "PASS \(name)" : "FAIL \(name)")
            ok = ok && condition
        }
        let model = AgentStreamModel(probeSessionID: "files")
        model.ingestForProbe(#"{"type":"session_started","seq":1,"agent":"codex","capabilities":["images","files"]}"#)
        model.ingestForProbe(#"{"type":"configuration_applied","seq":2,"model":"codex"}"#)
        let pdf = root.appendingPathComponent("需求说明.pdf")
        let csv = root.appendingPathComponent("数据.csv")
        try! Data("%PDF-1.7\nfixture".utf8).write(to: pdf)
        try! Data("name,value\nexample,42".utf8).write(to: csv)
        model.attach(urls: [pdf, csv])
        _ = ProbeSupport.waitFor(timeout: 2) { !model.loadingAttachments }
        check("PDF and CSV attach as files", model.pendingFiles.map(\.name) == ["需求说明.pdf", "数据.csv"] && model.pendingImages.isEmpty)
        check("file-only message can be sent", model.hasPendingAttachments && model.canAcceptPrompt)
        let removed = model.pendingFiles[0].id
        model.removePending(removed)
        check("attachments can be removed", model.pendingFiles.count == 1)
        model.attach(urls: [root])
        _ = ProbeSupport.waitFor(timeout: 2) { !model.loadingAttachments }
        check("directories report an error", model.error != nil && model.pendingFiles.count == 1)
        for _ in 0..<8 { model.attach(urls: [pdf]); _ = ProbeSupport.waitFor(timeout: 2) { !model.loadingAttachments } }
        check("file count shares the eight-attachment limit", model.pendingFiles.count == 8 && model.error != nil)
        for file in model.pendingFiles { model.removePending(file.id) }
        let large = root.appendingPathComponent("large.bin")
        FileManager.default.createFile(atPath: large.path, contents: nil)
        let handle = try! FileHandle(forWritingTo: large)
        try! handle.truncate(atOffset: 20 * 1024 * 1024 + 1)
        try! handle.close()
        model.attach(urls: [large])
        _ = ProbeSupport.waitFor(timeout: 2) { !model.loadingAttachments }
        check("oversized file rejected before reading", model.pendingFiles.isEmpty && model.error != nil)
        model.ingestForProbe(#"{"type":"user_message","seq":3,"text":"","files":[{"id":"1-report.pdf","name":"需求说明.pdf","mime":"application/pdf"}]}"#)
        check("file-only history survives replay", model.messages.first?.files?.first?.name == "需求说明.pdf")
        if case .user(let row) = model.snapshots.first?.kind {
            check("filename reaches the transcript row", row.files.first?.name == "需求说明.pdf")
        } else { check("filename reaches the transcript row", false) }
        let cached = try! model.cachedPanelForProbe()
        let restored = AgentStreamModel(probeSessionID: "files-restored")
        try! restored.restorePanelForProbe(cached)
        check("files and capability survive disk cache", restored.supportsFiles && restored.messages.first?.files?.first?.name == "需求说明.pdf")
        var old = try! JSONSerialization.jsonObject(with: cached) as! [String: Any]
        old.removeValue(forKey: "supportsFiles")
        old.removeValue(forKey: "panelCapabilities") // The legacy schema had neither field.
        var messages = old["messages"] as! [[String: Any]]
        messages[0].removeValue(forKey: "files")
        old["messages"] = messages
        try! restored.restorePanelForProbe(JSONSerialization.data(withJSONObject: old))
        check("old cache still opens", !restored.supportsFiles && restored.messages.first?.files == nil)
        restored.attach(urls: [pdf])
        _ = ProbeSupport.waitFor(timeout: 2) { !restored.loadingAttachments }
        check("old runtime reports unsupported files", restored.pendingFiles.isEmpty && restored.error != nil)
        model.attach(urls: [pdf, csv])
        _ = ProbeSupport.waitFor(timeout: 2) { !model.loadingAttachments }
        model.ingestForProbe(#"{"type":"user_message","seq":4,"text":"文档更新了","files":[{"id":"2-package.zip","name":"OOM-device-HTTP-formal89-1.5.5.0-1027-145252.zip","mime":"application/zip"},{"id":"3-delivery.md","name":"OOM 上报后端与产品交付说明.md","mime":"text/markdown"}]}"#)
        _ = snapshot(model, defaultPath: "/tmp/texo-agentfiles.png")
        return ok
    }

    ///
    ///
    @MainActor
    static func imageCheck() -> Bool {
        var ok = true
        func check(_ name: String, _ condition: Bool) {
            print(condition ? "✓ \(name)" : "✗ \(name)")
            ok = ok && condition
        }

        let root = ProbeSupport.claimProbeRoot("agentimage")
        defer { ProbeSupport.releaseProbeRoot(root) }

        let session = "imgchk"
        let attachments = root
            .appendingPathComponent("agents", isDirectory: true)
            .appendingPathComponent(session, isDirectory: true)
            .appendingPathComponent("attachments", isDirectory: true)
        try? FileManager.default.createDirectory(at: attachments, withIntermediateDirectories: true)

        let source = NSImage(size: NSSize(width: 1200, height: 800))
        source.lockFocus()
        NSColor.systemTeal.setFill()
        NSRect(x: 0, y: 0, width: 1200, height: 800).fill()
        source.unlockFocus()
        guard let tiff = source.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:])
        else {
            print("✗ 造不出样张")
            return false
        }
        let imageID = "1789990345339-0-截屏.png"
        try? png.write(to: attachments.appendingPathComponent(imageID))

        let model = AgentStreamModel(probeSessionID: session)
        model.ingestForProbe(
            #"{"type":"session_started","seq":1,"agent":"codex","cwd":"/w","capabilities":["prompt","images"]}"#
        )
        model.ingestForProbe(
            #"{"type":"user_message","seq":2,"text":"这张图里是什么","images":[{"id":"\#(imageID)","name":"截屏.png","mime":"image/png"}]}"#
        )
        check("回放进来的那一句带着图的引用", model.messages.first?.images.count == 1)
        check("刚回放完缓存还是空的（字节不在事件里）", model.imageCache.isEmpty)

        let size = NSSize(width: 860, height: 620)
        let window = ProbeSupport.OffscreenWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: size.width, height: size.height),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        defer { window.orderOut(nil) }
        let pane = NSHostingView(rootView: AgentStreamView(model: model))
        pane.frame = NSRect(origin: .zero, size: size)
        window.contentView = pane
        window.makeKeyAndOrderFront(nil)
        let loaded = ProbeSupport.waitFor(timeout: 3) { model.imageCache[imageID] != nil }
        check("画出来之后，图从 attachments 读回来了", loaded)

        let thumb = model.imageCache[imageID]
        check("读回来的是缩略图，不是原图（长边 \(Int(thumb?.size.width ?? 0))，原图 1200）",
              thumb.map { $0.size.width <= 480 && $0.size.width > 100 } ?? false)

        var original: NSImage?
        var originalLoaded = false
        Task { original = await model.fullSizeImage(id: imageID, name: "截屏.png"); originalLoaded = true }
        _ = ProbeSupport.waitFor(timeout: 2) { originalLoaded }
        check("点开放大拿的是原图", (original?.size.width ?? 0) >= 1200)
        _ = snapshot(model, defaultPath: "/tmp/texo-agentimage.png")

        window.contentView = NSHostingView(rootView: Color.clear.frame(width: size.width, height: size.height))
        ProbeSupport.settle(0.3)
        let gone = AgentStreamModel(probeSessionID: session)
        gone.ingestForProbe(
            #"{"type":"session_started","seq":1,"agent":"codex","cwd":"/w","capabilities":["prompt","images"]}"#
        )
        gone.ingestForProbe(
            #"{"type":"user_message","seq":2,"text":"这张呢","images":[{"id":"没有这张.png","name":"没有这张.png","mime":"image/png"}]}"#
        )
        let missing = NSHostingView(rootView: AgentStreamView(model: gone))
        missing.frame = NSRect(origin: .zero, size: size)
        window.contentView = missing
        ProbeSupport.settle(1.0)
        check("附件不在时留着占位，缓存不塞脏东西", gone.imageCache.isEmpty)

        return ok
    }

    ///
    ///
    @MainActor
    static func orderCheck() -> Bool {
        var ok = true
        func check(_ name: String, _ condition: Bool) {
            print(condition ? "✓ \(name)" : "✗ \(name)")
            ok = ok && condition
        }

        let history: [String] = [
            #"{"type":"session_started","seq":1,"agent":"codex","cwd":"/w","capabilities":["prompt"]}"#,
            #"{"type":"user_message","seq":2,"text":"第一件事：先看看现在怎么写的"}"#,
            #"{"type":"assistant_message","seq":5,"item":"m1","text":"第一件事的答复。"}"#,
            #"{"type":"user_message","seq":6,"text":"第二件事：把那段改掉"}"#,
            #"{"type":"tool_requested","seq":7,"call_id":"c1","name":"shell","summary":"sed -i"}"#,
            #"{"type":"tool_started","seq":8,"call_id":"c1"}"#,
            #"{"type":"tool_completed","seq":9,"call_id":"c1","success":true,"display":"改好了"}"#,
            #"{"type":"assistant_message","seq":10,"item":"m2","text":"第二件事的答复。"}"#,
            #"{"type":"user_message","seq":11,"text":"第三件事：这一轮是刚刚才说的"}"#,
            #"{"type":"assistant_message","seq":14,"item":"m3","text":"第三件事的答复。"}"#,
        ]
        let buffered: [String] = [
            #"{"type":"user_message","seq":11,"text":"第三件事：这一轮是刚刚才说的"}"#,
            #"{"type":"assistant_delta","seq":12,"item":"m3","text":"第三件事"}"#,
            #"{"type":"assistant_delta","seq":13,"item":"m3","text":"的答复。"}"#,
            #"{"type":"assistant_message","seq":14,"item":"m3","text":"第三件事的答复。"}"#,
        ]

        let model = AgentStreamModel(probeSessionID: "agentorder")
        for line in buffered { model.ingestForProbe(line) }   // The host's buffered events arrive first.
        model.ingestForProbe(#"{"type":"replay_begin"}"#)     // The panel ignores this runtime boundary and orders events by seq.
        for line in history { model.ingestForProbe(line) }    // The full history requested by the panel arrives later.

        let seqs = model.messages.map { $0.id }
        let texts = model.messages.map { $0.role == .tool ? "[工具]" : String($0.text.prefix(6)) }
        print("  摆出来的顺序：\(zip(seqs, texts).map { "\($0.0):\($0.1)" }.joined(separator: " → "))")
        check("最早那句在最上面（现在第一条是 seq \(seqs.first ?? 0)）", seqs.first == 2)
        check("最新那句在最下面（\(model.messages.last?.text ?? "—")）",
              model.messages.last?.text == "第三件事的答复。")
        check("整段按 seq 单调", zip(seqs, seqs.dropFirst()).allSatisfy { $0 <= $1 })
        check("一条不多一条不少（\(model.messages.count) 条）", model.messages.count == 7)

        model.ingestForProbe(#"{"type":"user_message","seq":15,"text":"第四件事：重搭之后才说的"}"#)
        check("界线之后的新消息接在最后（最后一条 seq \(model.messages.last?.id ?? 0)）",
              model.messages.last?.id == 15)

        check("工具那条的 seq 没被挪动", model.messages.contains { $0.role == .tool && $0.id == 7 })

        let legacy = AgentStreamModel(probeSessionID: "agentorder-legacy")
        for line in buffered { legacy.ingestForProbe(line) }
        for line in history { legacy.ingestForProbe(line) }
        let legacySeqs = legacy.messages.map { $0.id }
        check("老 runtime（没有界线）也按 seq 摆对（\(legacySeqs.map(String.init).joined(separator: ","))）",
              legacySeqs == [2, 5, 6, 7, 10, 11, 12]
                  && legacy.messages.last?.text == "第三件事的答复。")

        let streaming = AgentStreamModel(probeSessionID: "agentorder-stream")
        streaming.ingestForProbe(#"{"type":"assistant_delta","seq":20,"item":"m9","text":"正在说"}"#)
        streaming.ingestForProbe(#"{"type":"replay_begin"}"#)
        for line in history { streaming.ingestForProbe(line) }
        streaming.ingestForProbe(#"{"type":"assistant_delta","seq":21,"item":"m9","text":"的后半句"}"#)
        check("旧消息插进来之后，delta 还是追在原来那条上",
              streaming.messages.last?.text == "正在说的后半句")
        check("追加没把别的气泡改掉（\(streaming.messages.count) 条）", streaming.messages.count == 8)

        let state = AgentStreamModel(probeSessionID: "agentorder-state")
        let stateHistory: [String] = [
            #"{"type":"session_started","seq":1,"agent":"codex","cwd":"/w","capabilities":["prompt","steer"]}"#,
            #"{"type":"model_selected","seq":2,"model":"gpt-5","effort":"high"}"#,
            #"{"type":"turn_started","seq":3}"#,
            #"{"type":"user_message","seq":4,"text":"把那段改掉"}"#,
            #"{"type":"tool_requested","seq":5,"call_id":"c9","name":"shell","summary":"rm -rf 了不得"}"#,
            #"{"type":"approval_required","seq":6,"approval_id":"a1","call_id":"c9","name":"shell","summary":"rm -rf 了不得"}"#,
            #"{"type":"approval_resolved","seq":7,"approval_id":"a1","call_id":"c9","decision":"approve"}"#,
            #"{"type":"tool_completed","seq":8,"call_id":"c9","success":true,"display":"改好了"}"#,
            #"{"type":"assistant_message","seq":9,"item":"m1","text":"改完了。"}"#,
            #"{"type":"turn_completed","seq":10}"#,
        ]
        for line in stateHistory.suffix(4) { state.ingestForProbe(line) }
        state.ingestForProbe(#"{"type":"replay_begin"}"#)
        for line in stateHistory { state.ingestForProbe(line) }
        state.ingestForProbe(#"{"type":"replay_end"}"#)
        check("回放没把没在跑的会话拉回「正在思考」（busy=\(state.busy)）", !state.busy)
        check("回放没把批过的审批又举起来", state.pendingApproval == nil)
        check("同一次调用只有一行（\(state.messages.filter { $0.role == .tool }.count) 行）",
              state.messages.filter { $0.role == .tool }.count == 1)
        check("那一行停在「跑完了」", state.messages.first { $0.role == .tool }?.tool?.phase == .done(success: true))
        check("模型 / 强度从回放里补得回来（\(state.selectedModel ?? "—") · \(state.selectedEffort ?? "—")）",
              state.selectedModel == "gpt-5" && state.selectedEffort == "high")
        check("本事（steer）也补得回来", state.supportsSteer)

        let claude = AgentStreamModel(probeSessionID: "agentorder-claude")
        let claudeHistory: [String] = [
            #"{"type":"session_started","seq":1,"agent":"claude","cwd":"/w","capabilities":["prompt","model_select"]}"#,
            #"{"type":"model_catalog","seq":3,"models":[{"id":"claude-opus-5-5","name":"Opus 5.5","efforts":["medium","high"]}]}"#,
            #"{"type":"model_selected","seq":9,"model":"claude-opus-5-5[1m]","effort":"high"}"#,
            #"{"type":"configuration_applied","seq":15,"source":"claude","model":"claude-opus-5-5[1m]"}"#,
            #"{"type":"turn_completed","seq":2459}"#,
            #"{"type":"configuration_applied","seq":2460,"source":"claude","model":"claude-opus-5-5[1m]"}"#,
        ]
        for line in claudeHistory.suffix(2) { claude.ingestForProbe(line) }
        claude.ingestForProbe(#"{"type":"replay_begin"}"#)
        for line in claudeHistory { claude.ingestForProbe(line) }
        claude.ingestForProbe(#"{"type":"replay_end"}"#)
        check("每轮的 configuration_applied 挡不住回放里的模型 / 强度（\(claude.selectedModel ?? "—") · \(claude.selectedEffort ?? "—")）",
              claude.selectedModel == "claude-opus-5-5[1m]" && claude.selectedEffort == "high")
        state.ingestForProbe(#"{"type":"turn_started","seq":11}"#)
        check("界线之后真开跑就认（busy=\(state.busy)）", state.busy)

        let long = AgentStreamModel(probeSessionID: "agentorder-long")
        let longHistory: [String] = [
            #"{"type":"session_started","seq":1,"agent":"codex","cwd":"/w","capabilities":["prompt"]}"#,
            #"{"type":"turn_started","seq":2}"#,
            #"{"type":"user_message","seq":3,"text":"这一轮很长"}"#,
            #"{"type":"approval_required","seq":4,"approval_id":"a2","call_id":"c8","name":"shell","summary":"cargo build"}"#,
            #"{"type":"approval_resolved","seq":5,"approval_id":"a2","call_id":"c8","decision":"approve"}"#,
            #"{"type":"tool_completed","seq":6,"call_id":"c8","success":true,"display":"编完了"}"#,
        ]
        for line in longHistory.suffix(2) { long.ingestForProbe(line) }   // Only a middle segment remains in the buffer.
        long.ingestForProbe(#"{"type":"replay_begin"}"#)
        for line in longHistory { long.ingestForProbe(line) }
        long.ingestForProbe(#"{"type":"replay_end"}"#)
        check("开头被缓冲挤掉的那一轮，回放认得出还在跑（busy=\(long.busy)）", long.busy)
        check("同一轮里批过的审批没被回放举起来", long.pendingApproval == nil)

        return ok
    }


    ///
    @MainActor
    static func deckCheck() -> Bool {
        var ok = true
        func check(_ name: String, _ condition: Bool) {
            print(condition ? "✓ \(name)" : "✗ \(name)")
            ok = ok && condition
        }

        func fill(_ m: AgentStreamModel, _ who: String, _ n: Int) {
            m.ingestForProbe(
                #"{"type":"session_started","seq":1,"agent":"claude","cwd":"/w/\#(who)","capabilities":["prompt","cancel"]}"#
            )
            m.ingestForProbe(#"{"type":"configuration_applied","seq":2,"model":"claude-opus-5"}"#)
            var seq = 3
            for i in 0..<n {
                m.ingestForProbe(#"{"type":"user_message","seq":\#(seq),"text":"\#(who) 的第 \#(i) 件事：把这一段改掉。"}"#)
                seq += 1
                m.ingestForProbe(
                    #"{"type":"assistant_delta","seq":\#(seq),"item":"m\#(i)","text":"好的，\#(who) 第 \#(i) 段的改法是先看现在怎么写的，再动手。这一句故意写长一点，好让这段对话滚得起来。"}"#
                )
                seq += 1
            }
        }

        let a = AgentStreamModel(probeSessionID: "deck-a")
        let b = AgentStreamModel(probeSessionID: "deck-b")
        fill(a, "甲", 16)
        fill(b, "乙", 16)

        var aTicks = 0, bTicks = 0
        let sinks = [
            a.paneGate.objectWillChange.sink { _ in MainActor.assumeIsolated { aTicks += 1 } },
            b.paneGate.objectWillChange.sink { _ in MainActor.assumeIsolated { bTicks += 1 } },
        ]
        defer { sinks.forEach { $0.cancel() } }

        let size = NSSize(width: 860, height: 620)
        let showing = ProbeBox(value: "a")
        let deck = ZStack(alignment: .topLeading) {
            DeckSlot(model: a, showing: showing, me: "a")
            DeckSlot(model: b, showing: showing, me: "b")
        }
        .frame(width: size.width, height: size.height)
        .preferredColorScheme(.dark)

        let window = ProbeSupport.OffscreenWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: size.width, height: size.height),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        let hosting = NSHostingView(rootView: deck)
        hosting.frame = NSRect(origin: .zero, size: size)
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        ProbeSupport.settle(1.0)

        guard let aScroll = anyTranscriptScroller(in: hosting) else {
            print("✗ 摆不出对话那只 NSScrollView")
            return false
        }
        let aDoc = aScroll.documentView?.frame.height ?? 0
        check("甲这块画出来了（文档 \(Int(aDoc)) 点）", aDoc > 400)
        shoot(hosting, to: "/tmp/texo-deck-a.png", what: "甲在前")

        if let input = inputBoxes(in: hosting).first(where: { !$0.isHidden })?
            .documentView as? NSTextView {
            window.makeFirstResponder(input)
            input.insertText("甲这边打了一半", replacementRange: NSRange(location: 0, length: 0))
            ProbeSupport.settle(0.3)
        }
        check("字落在露面那块（甲）的草稿里，没串到藏着的乙（甲「\(a.composer.draft)」/ 乙「\(b.composer.draft)」）",
              a.composer.draft == "甲这边打了一半" && b.composer.draft.isEmpty)
        let aScrollBefore = ObjectIdentifier(aScroll)

        bTicks = 0
        var seq = 400
        for i in 0..<10 {
            b.ingestForProbe(#"{"type":"assistant_delta","seq":\#(seq),"item":"z\#(i)","text":"乙在后台又说了一段话，这段话不该让那块藏着的面板重画。"}"#)
            seq += 1
            ProbeSupport.settle(0.05)
        }
        check("乙藏着时，闸一次都没放过去（放了 \(bTicks) 次）", bTicks == 0)

        bTicks = 0
        showing.value = "b"
        ProbeSupport.settle(1.0)
        check("切过去之后补了一次（补了 \(bTicks) 次）", bTicks >= 1)
        guard let bScroll = frontScroller(in: hosting, excluding: aScrollBefore) else {
            print("✗ 切过去之后找不到乙那只 NSScrollView")
            return false
        }
        let bDoc = bScroll.documentView?.frame.height ?? 0
        let bGap = bDoc - bScroll.contentView.bounds.maxY
        check("乙这块画出来了，而且落在底部（文档 \(Int(bDoc)) 点，离底 \(Int(bGap)) 点）",
              bDoc > 400 && bGap < 24)
        let shownInputs = inputBoxes(in: hosting).filter { !$0.isHidden }
        check("露在外面的输入框只有一只（数出 \(shownInputs.count) 只）", shownInputs.count == 1)
        shoot(hosting, to: "/tmp/texo-deck-b.png", what: "乙在前")

        showing.value = "a"
        ProbeSupport.settle(0.8)
        let stillSame = anyTranscriptScroller(in: hosting).map { ObjectIdentifier($0) == aScrollBefore } ?? false
        check("切回甲，还是原来那只面板（没被拆建过）", stillSame)
        check("甲那半句话还在（model 里：「\(a.composer.draft)」）", a.composer.draft == "甲这边打了一半")

        window.orderOut(nil)
        return ok
    }


    ///
    @MainActor
    static func deckShot() -> Bool {
        let home = ProbeSupport.claimProbeRoot()
        defer { ProbeSupport.releaseProbeRoot(home) }

        let model = WorkspaceModel()
        model.workspaces = Workspaces(list: [Workspace(id: "probe-deck", name: "那一摞")])
        guard let one = agentSession(id: "aaaaaa", title: "Claude · 甲"),
              let two = agentSession(id: "bbbbbb", title: "Claude · 乙")
        else {
            print("✗ 造不出 agent_stream 会话")
            return false
        }
        model.ingestForProbe([one, two])
        model.open(one)

        let size = NSSize(width: 1280, height: 760)
        let hosting = NSHostingView(rootView: RootView(model: model).preferredColorScheme(.dark))
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = ProbeSupport.OffscreenWindow(
            contentRect: hosting.frame, styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        ProbeSupport.settle(1.2)

        let inDeck = model.liveAgentPanes(in: model.activeWindow).map(\.session.id)
        print("  · 那一摞里此刻有：\(inDeck.joined(separator: "、"))")
        shoot(hosting, to: "/tmp/texo-deckshot-a.png", what: "开着甲")

        model.open(two)
        ProbeSupport.settle(1.2)
        shoot(hosting, to: "/tmp/texo-deckshot-b.png", what: "切到乙")
        let after = model.liveAgentPanes(in: model.activeWindow).map(\.session.id)
        print("  · 切过去之后那一摞里有：\(after.joined(separator: "、"))")

        window.orderOut(nil)
        return after.count == 2
    }

    private static func agentSession(id: String, title: String) -> Session? {
        let json = """
        {"id":"\(id)","title":"\(title)","kind":"agent_stream",
         "command":["texo","claude-app"],"cwd":"/tmp","state":"idle",
         "liveness":"hosted","socket":"/tmp/texo-probe-deck-\(id).sock"}
        """
        return try? JSONDecoder().decode(Session.self, from: Data(json.utf8))
    }


    ///
    ///
    ///
    @MainActor
    static func scrollCost() -> Bool {
        struct Row: Identifiable { let id: Int; let text: String }
        let rows = (0..<160).map { i in
            Row(id: i, text: i % 5 == 0
                ? "**第 \(i) 段**：这一段里有 `行内代码`、一条列表：\n\n- 头一件事\n- 第二件事\n\n然后再说一句收尾的话。"
                : "好的，第 \(i) 段的改法是先看现在怎么写的，再动手。这一句故意写长一点，好让这段对话滚得起来，也好让排版真的要干活。")
        }

        enum Style: String, CaseIterable { case full, noKeeper, noSelection, plain }

        struct Transcript: View {
            let rows: [Row]
            let style: Style
            let model: AgentStreamModel
            var body: some View {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        ForEach(rows) { row in line(row) }
                    }
                    .frame(maxWidth: 760, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 16)
                    .background {
                        if style != .noKeeper { TranscriptScrollKeeper(model: model) }
                    }
                }
            }

            @ViewBuilder
            private func line(_ row: Row) -> some View {
                switch style {
                case .plain:
                    Text(row.text).font(.system(size: 14))
                        .frame(maxWidth: .infinity, alignment: .leading)
                case .noSelection:
                    AgentMarkdownView(text: row.text, bodySize: 14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                case .full, .noKeeper:
                    AgentMarkdownView(text: row.text, bodySize: 14)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }

        print("  每帧「挪一格 + 布局 + 画出来」的主线程耗时（毫秒）")
        var ok = true
        for style in Style.allCases {
            let model = AgentStreamModel(probeSessionID: "scrollperf-\(style.rawValue)")
            let size = NSSize(width: 860, height: 620)
            let hosting = NSHostingView(
                rootView: Transcript(rows: rows, style: style, model: model)
                    .frame(width: size.width, height: size.height)
                    .preferredColorScheme(.dark)
            )
            hosting.frame = NSRect(origin: .zero, size: size)
            let window = ProbeSupport.OffscreenWindow(
                contentRect: NSRect(x: -10_000, y: -10_000, width: size.width, height: size.height),
                styleMask: [.titled], backing: .buffered, defer: false
            )
            window.contentView = hosting
            window.makeKeyAndOrderFront(nil)
            ProbeSupport.settle(1.0)

            guard let scroller = transcriptScroller(in: hosting) else {
                print("  ✗ \(style.rawValue)：摆不出滚动视图")
                ok = false
                window.orderOut(nil)
                continue
            }
            let reach = max(0, (scroller.documentView?.frame.height ?? 0) - scroller.contentView.bounds.height)
            scroller.contentView.scroll(to: NSPoint(x: 0, y: reach))
            scroller.reflectScrolledClipView(scroller.contentView)
            ProbeSupport.settle(0.6)

            var costs: [Double] = []
            var y = reach
            for _ in 0..<120 {
                y = max(0, y - 24)
                let t0 = CFAbsoluteTimeGetCurrent()
                scroller.contentView.scroll(to: NSPoint(x: 0, y: y))
                scroller.reflectScrolledClipView(scroller.contentView)
                hosting.layoutSubtreeIfNeeded()
                RunLoop.main.run(mode: .default, before: Date())
                costs.append((CFAbsoluteTimeGetCurrent() - t0) * 1000)
            }
            window.orderOut(nil)

            let prepared = (scroller.documentView?.preparedContentRect ?? .zero).height
            let visible = (scroller.documentView?.visibleRect ?? .zero).height
            let overdraw = prepared - visible
            let sorted = costs.sorted()
            let mid = sorted[sorted.count / 2]
            let p95 = sorted[Int(Double(sorted.count) * 0.95)]
            let over = costs.filter { $0 > 16.7 }.count
            print(String(
                format: "  %-12s 中位 %5.1f · p95 %5.1f · 超预算 %d/120 帧 · 预绘制多画 %.0f 点",
                (style.rawValue as NSString).utf8String!, mid, p95, over, overdraw
            ))
        }
        return ok
    }


    ///
    ///
    @MainActor
    static func realScrollCost() -> Bool {
        let probeRoot = ProbeSupport.claimProbeRoot("scrollreal")
        defer { ProbeSupport.releaseProbeRoot(probeRoot) }
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".texo/agents")
        let logs = (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.fileSizeKey]
        )) ?? []
        let biggest = logs
            .map { $0.appendingPathComponent("events.jsonl") }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
            .max { a, b in
                let sa = (try? a.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                let sb = (try? b.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                return sa < sb
            }
        let source = ProcessInfo.processInfo.environment["TEXO_SCROLL_EVENTS_PATH"]
            .map { URL(fileURLWithPath: $0) } ?? biggest
        guard let biggest = source, let handle = try? String(contentsOf: biggest, encoding: .utf8) else {
            print("  （本机 ~/.texo/agents 下没有 events.jsonl，这一趟跳过）")
            return true
        }
        let lines = handle.split(separator: "\n").map(String.init)
        let feed = Array(lines.suffix(2500))
        var workspace: WorkspaceModel?
        let model: AgentStreamModel
        if ProcessInfo.processInfo.environment["TEXO_SCROLL_ROOT"] == "1" {
            let ws = WorkspaceModel()
            ws.workspaces = Workspaces(list: [Workspace(id: "scroll-root", name: "Scroll")])
            let sessions = (0..<6).compactMap { agentSession(id: "scr\($0)zz", title: "Scroll \($0)") }
            ws.ingestForProbe(sessions)
            for session in sessions { ws.open(session) }
            guard let last = sessions.last,
                  let stream = ws.liveAgentPanes(in: ws.activeWindow).first(where: { $0.session.id == last.id })?.stream else { return false }
            for pane in ws.liveAgentPanes(in: ws.activeWindow) where pane.stream !== stream {
                for line in feed { pane.stream.ingestForProbe(line) }
            }
            workspace = ws
            model = stream
        } else {
            model = AgentStreamModel(probeSessionID: "scrollreal")
        }
        let t0 = CFAbsoluteTimeGetCurrent()
        for line in feed { model.ingestForProbe(line) }
        let parse = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        print(String(format: "  真货：%@ 的最后 %d 条事件 → %d 条消息（解析 %.0f 毫秒）",
                     biggest.deletingLastPathComponent().lastPathComponent,
                     feed.count, model.messages.count, parse))
        let sizes = model.messages.map { $0.text.utf8.count }.sorted()
        let total = sizes.reduce(0, +)
        print(String(format: "  正文一共 %.0f KB · 最长一条 %.1f KB · 中位 %d 字节 · 超 8 KB 的 %d 条",
                     Double(total) / 1024, Double(sizes.last ?? 0) / 1024,
                     sizes[sizes.count / 2], sizes.filter { $0 > 8192 }.count))
        var byRole: [String: Int] = [:]
        for m in model.messages {
            let key = switch m.role {
            case .user: "user"; case .assistant: "assistant"; case .tool: "tool"
            case .notice: "notice"; case .error: "error"; case .reasoning: "reasoning"
            }
            byRole[key, default: 0] += m.text.utf8.count + (m.tool?.output.utf8.count ?? 0)
        }
        print("  按角色分：" + byRole.sorted { $0.value > $1.value }
            .map { "\($0.key) \($0.value / 1024)KB" }.joined(separator: " · "))

        guard model.messages.count > 20 else {
            print("  （解出来的消息太少，这一趟什么都没量到）")
            return true
        }

        if ProcessInfo.processInfo.environment["TEXO_SCROLL_EXPAND"] == "1" {
            for row in model.rows {
                if case .tools = row { model.toggleGroup(row.id) }
            }
            for message in model.messages where message.role == .tool {
                model.toggleTool(message.id)
            }
        }

        enum Layer: String, CaseIterable { case 真面板, 只画文本, 纯Text }
        let which = ProcessInfo.processInfo.environment["TEXO_SCROLL_LAYER"] ?? "真面板"
        let layer = Layer.allCases.first { $0.rawValue == which } ?? .真面板
        print("  这一趟画的是：\(layer.rawValue)")

        struct Bare: View {
            let messages: [AgentStreamMessage]
            let markdown: Bool
            var body: some View {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        ForEach(messages) { m in
                            if markdown {
                                AgentMarkdownView(text: m.text, bodySize: 14)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            } else {
                                Text(m.text).font(.system(size: 14))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .frame(maxWidth: 760, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .padding(16)
                }
            }
        }

        let size = NSSize(width: 980, height: 700)
        let hosting = switch layer {
        case .真面板:
            NSHostingView(
                rootView: AnyView(Group {
                    if let workspace { RootView(model: workspace) }
                    else { AgentStreamView(model: model) }
                }
                    .frame(width: size.width, height: size.height)
                    .preferredColorScheme(.dark))
            )
        case .只画文本:
            NSHostingView(
                rootView: AnyView(Bare(messages: model.messages, markdown: true)
                    .frame(width: size.width, height: size.height)
                    .preferredColorScheme(.dark))
            )
        case .纯Text:
            NSHostingView(
                rootView: AnyView(Bare(messages: model.messages, markdown: false)
                    .frame(width: size.width, height: size.height)
                    .preferredColorScheme(.dark))
            )
        }
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = ProbeSupport.OffscreenWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: size.width, height: size.height),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        ProbeSupport.settle(2.0)

        // In RootView the first scroller belongs to the sidebar. Only the
        // selected model's bottom marker identifies the intended transcript.
        let candidate = anyTranscriptScroller(in: hosting)
        guard let scroller = candidate else {
            print("  ✗ 摆不出滚动视图")
            window.orderOut(nil)
            return false
        }
        let docHeight = scroller.documentView?.frame.height ?? 0
        let reach = max(0, docHeight - scroller.contentView.bounds.height)
        print(String(format: "  排出来 %.0f 点高，可滚 %.0f 点", docHeight, reach))
        guard reach > 500 else {
            print("  （滚不动，这一趟什么都没量到）")
            window.orderOut(nil)
            return ProcessInfo.processInfo.environment["TEXO_SCROLL_NATIVE"] != "1"
        }

        if ProcessInfo.processInfo.environment["TEXO_SCROLL_NATIVE"] == "1" {
            var lowest = scroller.contentView.bounds.minY
            var highest = lowest
            for pass in 0..<8 {
                let direction: Int32 = pass.isMultiple(of: 2) ? 1 : -1
                print("  native pass \(pass) at \(Int(scroller.contentView.bounds.minY))")
                for frame in 0..<90 {
                    guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                        wheelCount: 1, wheel1: direction * 60, wheel2: 0, wheel3: 0) else { return false }
                    cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                    cg.setIntegerValueField(.scrollWheelEventScrollPhase,
                        value: Int64((frame == 0 ? CGScrollPhase.began : CGScrollPhase.changed).rawValue))
                    guard let event = NSEvent(cgEvent: cg) else { return false }
                    scroller.scrollWheel(with: event)
                    RunLoop.main.run(until: Date().addingTimeInterval(0.012))
                    lowest = min(lowest, scroller.contentView.bounds.minY)
                    highest = max(highest, scroller.contentView.bounds.minY)
                }
                if let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                    wheelCount: 1, wheel1: 0, wheel2: 0, wheel3: 0) {
                    cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                    cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(CGScrollPhase.ended.rawValue))
                    if let event = NSEvent(cgEvent: cg) { scroller.scrollWheel(with: event) }
                }
                ProbeSupport.settle(0.2)
            }
            window.orderOut(nil)
            let moved = highest - lowest > 500
            print("  \(moved ? "PASS" : "FAIL") native scrolling covered \(Int(highest - lowest)) points")
            return moved
        }

        let seconds = Double(ProcessInfo.processInfo.environment["TEXO_SCROLL_SECONDS"] ?? "") ?? 0
        if seconds > 0 {
            print("  采样模式：来回滚 \(Int(seconds)) 秒（pid \(ProcessInfo.processInfo.processIdentifier)）")
            let until = Date().addingTimeInterval(seconds)
            var y = reach
            var dir: CGFloat = -24
            while Date() < until {
                y += dir
                if y <= 0 || y >= reach { dir = -dir; y = min(max(y, 0), reach) }
                scroller.contentView.scroll(to: NSPoint(x: 0, y: y))
                scroller.reflectScrolledClipView(scroller.contentView)
                hosting.layoutSubtreeIfNeeded()
                if let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
                    hosting.cacheDisplay(in: hosting.bounds, to: rep)
                }
            }
            window.orderOut(nil)
            return true
        }

        var costs: [Double] = []
        var y = reach
        for _ in 0..<150 {
            y = max(0, y - 24)
            let t = CFAbsoluteTimeGetCurrent()
            TranscriptScrollProbe.userScroll(scroller, to: y)
            hosting.layoutSubtreeIfNeeded()
            RunLoop.main.run(mode: .default, before: Date())   // Let this cycle's invalidations finish.
            costs.append((CFAbsoluteTimeGetCurrent() - t) * 1000)
        }
        window.orderOut(nil)

        let sorted = costs.sorted()
        let mid = sorted[sorted.count / 2]
        let p95 = sorted[Int(Double(sorted.count) * 0.95)]
        let worst = sorted.last ?? 0
        let over = costs.filter { $0 > 16.7 }.count
        print(String(format: "  每帧：中位 %.1f · p95 %.1f · 最差 %.1f · 超 16.7 毫秒的 %d/150 帧",
                     mid, p95, worst, over))
        return true
    }


    ///
    ///
    @MainActor
    static func deckLayerCost() -> Bool {
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".texo/agents")
        let logs = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        let biggest = logs.map { $0.appendingPathComponent("events.jsonl") }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
            .max { a, b in
                let sa = (try? a.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                let sb = (try? b.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                return sa < sb
            }
        guard let biggest, let text = try? String(contentsOf: biggest, encoding: .utf8) else {
            print("  （本机没有真实对话记录，跳过）")
            return true
        }
        let feed = Array(text.split(separator: "\n").map(String.init).suffix(2000))

        for count in [1, 3, 6] {
            let models = (0..<count).map { i -> AgentStreamModel in
                let m = AgentStreamModel(probeSessionID: "layers-\(count)-\(i)")
                for line in feed { m.ingestForProbe(line) }
                m.paneGate.setVisible(i == 0)
                return m
            }
            let size = NSSize(width: 980, height: 700)
            let deck = ZStack(alignment: .topLeading) {
                ForEach(Array(models.enumerated()), id: \.offset) { index, m in
                    AgentStreamView(model: m)
                        .frame(width: size.width, height: size.height)
                        .opacity(index == 0 ? 1 : 0)
                        .allowsHitTesting(index == 0)
                        .zIndex(index == 0 ? 1 : 0)
                }
            }
            .frame(width: size.width, height: size.height)
            .preferredColorScheme(.dark)

            let hosting = NSHostingView(rootView: deck)
            hosting.frame = NSRect(origin: .zero, size: size)
            let window = ProbeSupport.OffscreenWindow(
                contentRect: NSRect(x: -10_000, y: -10_000, width: size.width, height: size.height),
                styleMask: [.titled], backing: .buffered, defer: false
            )
            window.contentView = hosting
            window.makeKeyAndOrderFront(nil)
            ProbeSupport.settle(1.5)

            var costs: [Double] = []
            for _ in 0..<30 {
                let t = CFAbsoluteTimeGetCurrent()
                if let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
                    hosting.cacheDisplay(in: hosting.bounds, to: rep)
                }
                costs.append((CFAbsoluteTimeGetCurrent() - t) * 1000)
            }
            window.orderOut(nil)
            let sorted = costs.sorted()
            print(String(format: "  常驻 %d 块：合成一帧中位 %.1f 毫秒（最差 %.1f）",
                         count, sorted[sorted.count / 2], sorted.last ?? 0))
        }
        return true
    }


    ///
    ///
    @MainActor
    static func deckChurnCost() -> Bool {
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".texo/agents")
        let logs = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        let biggest = logs.map { $0.appendingPathComponent("events.jsonl") }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
            .max { a, b in
                let sa = (try? a.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                let sb = (try? b.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                return sa < sb
            }
        guard let biggest, let text = try? String(contentsOf: biggest, encoding: .utf8) else {
            print("  （本机没有真实对话，跳过）"); return true
        }
        let feed = Array(text.split(separator: "\n").map(String.init).suffix(2000))

        final class Churn: ObservableObject { @Published var tick = 0 }

        struct Deck: View {
            let models: [AgentStreamModel]
            @ObservedObject var churn: Churn
            var body: some View {
                ZStack(alignment: .topLeading) {
                    let _ = churn.tick
                    ForEach(Array(models.enumerated()), id: \.offset) { index, m in
                        AgentStreamView(model: m)
                            .frame(width: 980, height: 700)
                            .opacity(index == 0 ? 1 : 0)
                            .allowsHitTesting(index == 0)
                    }
                }
            }
        }

        for count in [1, 3, 6] {
            let models = (0..<count).map { i -> AgentStreamModel in
                let m = AgentStreamModel(probeSessionID: "churn-\(count)-\(i)")
                for line in feed { m.ingestForProbe(line) }
                m.paneGate.setVisible(i == 0)
                return m
            }
            let churn = Churn()
            let hosting = NSHostingView(
                rootView: Deck(models: models, churn: churn)
                    .frame(width: 980, height: 700).preferredColorScheme(.dark)
            )
            hosting.frame = NSRect(x: 0, y: 0, width: 980, height: 700)
            let window = ProbeSupport.OffscreenWindow(
                contentRect: NSRect(x: -10_000, y: -10_000, width: 980, height: 700),
                styleMask: [.titled], backing: .buffered, defer: false
            )
            window.contentView = hosting
            window.makeKeyAndOrderFront(nil)
            ProbeSupport.settle(1.5)

            var costs: [Double] = []
            for _ in 0..<200 {
                let t = CFAbsoluteTimeGetCurrent()
                churn.tick += 1
                hosting.layoutSubtreeIfNeeded()
                RunLoop.main.run(mode: .default, before: Date())
                costs.append((CFAbsoluteTimeGetCurrent() - t) * 1000)
            }
            window.orderOut(nil)
            let sorted = costs.sorted()
            print(String(format: "  常驻 %d 块：每来一条事件 中位 %.2f 毫秒（p95 %.2f · 总 %.0f）",
                         count, sorted[sorted.count/2], sorted[Int(Double(sorted.count)*0.95)],
                         costs.reduce(0,+)))
        }
        return true
    }


    ///
    /// See `AgentComposerView.composerOptionsRow`.
    ///
    ///
    @MainActor
    static func composerChurnCost() -> Bool {
        let popups = PopUpInitCounter.install()

        final class Churn: ObservableObject { @Published var tick = 0 }

        struct Deck: View, Equatable {
            nonisolated static func == (a: Deck, b: Deck) -> Bool {
                a.models.map(ObjectIdentifier.init) == b.models.map(ObjectIdentifier.init) && a.size == b.size
            }
            let models: [AgentStreamModel]
            let size: CGSize
            var body: some View {
                ZStack(alignment: .topLeading) {
                    ForEach(Array(models.enumerated()), id: \.offset) { index, m in
                        AgentStreamView(model: m)
                            .frame(width: size.width, height: size.height)
                            .opacity(index == 0 ? 1 : 0)
                            .allowsHitTesting(index == 0)
                            .zIndex(index == 0 ? 1 : 0)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }

        struct Detail: View {
            let models: [AgentStreamModel]
            let size: CGSize
            let jiggle: Bool
            @ObservedObject var churn: Churn
            var body: some View {
                GeometryReader { _ in
                    ZStack(alignment: .topLeading) {
                        let narrower: CGFloat = jiggle && churn.tick % 2 == 1 ? 1 : 0
                        Deck(models: models, size: CGSize(width: size.width - narrower, height: size.height))
                            .equatable()
                    }
                }
            }
        }

        enum Push: String, CaseIterable {
            case rebody = "只重算"
            case usage = "额度变了"
            case width = "宽度抖一下"
        }

        let paneEvents = [
            #"{"type":"session_started","seq":1,"agent":"claude","cwd":"/Users/demo/projects/texo","capabilities":["prompt","images","model_select","user_input","permission_mode"]}"#,
            #"{"type":"model_catalog","seq":2,"models":[{"id":"claude-fable-5-1","name":"Claude Fable 5.1","description":"最强的一档","efforts":["low","medium","high","xhigh","max"],"default_effort":null,"images":true,"is_default":false},{"id":"claude-opus-5","name":"Claude Opus 5","description":"日常写代码够用","efforts":["low","medium","high","xhigh","max"],"default_effort":null,"images":true,"is_default":false}]}"#,
            #"{"type":"permission_modes","seq":3,"modes":[{"id":"default","name":"默认","description":""},{"id":"acceptEdits","name":"自动接受改动","description":""},{"id":"plan","name":"计划模式","description":""}]}"#,
            #"{"type":"model_selected","seq":4,"model":"claude-opus-5","effort":"xhigh"}"#,
            #"{"type":"permission_mode_selected","seq":5,"mode":"default"}"#,
            #"{"type":"configuration_applied","seq":6,"source":"claude","model":"claude-opus-5","session_id":"probe"}"#,
            #"{"type":"user_message","seq":7,"text":"看一下这次为什么卡"}"#,
            #"{"type":"assistant_delta","seq":8,"text":"先排除环境，再录一段时间轴采样。"}"#,
            #"{"type":"turn_completed","seq":9}"#,
        ]
        func paneModel(_ id: String) -> AgentStreamModel {
            let m = AgentStreamModel(probeSessionID: id)
            for line in paneEvents { m.ingestForProbe(line) }
            return m
        }

        var ok = true
        let bumps = 40
        for (label, width) in [("宽 980", CGFloat(980)), ("窄 420", CGFloat(420))] {
            for push in Push.allCases {
                let size = CGSize(width: width, height: 700)
                let models = (0..<4).map { i in
                    let m = paneModel("composerchurn-\(Int(width))-\(push)-\(i)")
                    m.paneGate.setVisible(i == 0)
                    return m
                }
                let churn = Churn()
                let hosting = NSHostingView(
                    rootView: Detail(models: models, size: size, jiggle: push == .width, churn: churn)
                        .frame(width: size.width, height: size.height).preferredColorScheme(.dark)
                )
                hosting.frame = NSRect(origin: .zero, size: size)
                let window = ProbeSupport.OffscreenWindow(
                    contentRect: NSRect(x: -10_000, y: -10_000, width: size.width, height: size.height),
                    styleMask: [.titled], backing: .buffered, defer: false
                )
                window.contentView = hosting
                window.makeKeyAndOrderFront(nil)
                ProbeSupport.settle(1.0)
                guard popups.count > 0 else {
                    print("✗ \(label) · \(push.rawValue)：挂上去一只菜单都没造出来，这把尺子量不到东西")
                    ok = false
                    window.orderOut(nil)
                    continue
                }

                popups.count = 0
                var costs: [Double] = []
                for tick in 1...bumps {
                    let t = CFAbsoluteTimeGetCurrent()
                    switch push {
                    case .rebody, .width:
                        churn.tick += 1
                    case .usage:
                        models[0].ingestForProbe(
                            #"{"type":"rate_limit","seq":"# + "\(100 + tick)"
                                + #","five_hour":{"utilization":"# + "\(Double(tick % 50) / 100)" + "}}"
                        )
                    }
                    hosting.layoutSubtreeIfNeeded()
                    RunLoop.main.run(mode: .default, before: Date())
                    costs.append((CFAbsoluteTimeGetCurrent() - t) * 1000)
                }
                let made = popups.count
                window.orderOut(nil)
                let sorted = costs.sorted()
                print(String(
                    format: "  %@ · 4 块 · %@：每推一次新造 %.1f 只 NSPopUpButton · 中位 %.2f 毫秒（p95 %.2f）",
                    label, push.rawValue, Double(made) / Double(bumps), sorted[sorted.count / 2],
                    sorted[Int(Double(sorted.count) * 0.95)]
                ))
                let passed = made == 0
                print(passed
                    ? "✓ \(label) · \(push.rawValue)：菜单一只都没重建"
                    : "✗ \(label) · \(push.rawValue)：\(bumps) 次推送重建了 \(made) 只菜单")
                ok = ok && passed
            }
        }
        return composerChurnRoot(popups: popups, paneEvents: paneEvents) && ok
    }

    ///
    ///
    @MainActor
    private static func composerChurnRoot(popups: PopUpInitCounter, paneEvents: [String]) -> Bool {
        let home = ProbeSupport.claimProbeRoot("composerchurn")
        defer { ProbeSupport.releaseProbeRoot(home) }

        func session(_ json: String) -> Session? {
            try? JSONDecoder().decode(Session.self, from: Data(json.utf8))
        }
        func flipper(_ tick: Int) -> Session? {
            session("""
            {"id":"flipzz","title":"codex","kind":"terminal","command":["codex"],"cwd":"/tmp",
             "login":true,"state":"waiting","why":"查看结果","task":"完善 data-service OpenAPI",
             "content_title":"[ \(tick % 2 == 0 ? "!" : ".") ] Action Required | 完善 data-service OpenAPI",
             "liveness":"hosted","socket":"/tmp/texo-probe-composerchurn-flipzz.sock"}
            """)
        }

        var ok = true
        let bumps = 60
        for (label, width) in [("宽窗 1280", CGFloat(1280)), ("中窗 820", CGFloat(820)), ("窄窗 640", CGFloat(640))] {
            let model = WorkspaceModel()
            model.workspaces = Workspaces(list: [Workspace(id: "probe-composerchurn-\(Int(width))", name: "输入区")])
            let agents = (0..<4).compactMap { i in
                session("""
                {"id":"cc\(Int(width))\(i)","title":"Claude · \(i)","kind":"agent_stream",
                 "command":["texo","claude-app"],"cwd":"/tmp","state":"idle",
                 "liveness":"hosted","socket":"/tmp/texo-probe-composerchurn-\(Int(width))-\(i).sock"}
                """)
            }
            guard agents.count == 4, let first = flipper(0) else {
                print("✗ \(label)：造不出会话"); ok = false; continue
            }
            model.ingestForProbe(agents + [first])

            let size = NSSize(width: width, height: 760)
            let hosting = NSHostingView(rootView: RootView(model: model).preferredColorScheme(.dark))
            hosting.frame = NSRect(origin: .zero, size: size)
            let window = ProbeSupport.OffscreenWindow(
                contentRect: NSRect(x: -10_000, y: -10_000, width: size.width, height: size.height),
                styleMask: [.titled], backing: .buffered, defer: false
            )
            window.contentView = hosting
            window.makeKeyAndOrderFront(nil)
            for agent in agents.reversed() {
                model.open(agent)
                ProbeSupport.settle(0.4)
                model.agentStreamModel(for: agent).map { stream in
                    for line in paneEvents { stream.ingestForProbe(line) }
                }
            }
            ProbeSupport.settle(1.0)
            let inDeck = model.liveAgentPanes(in: model.activeWindow).count
            func popupsOnScreen(_ view: NSView) -> Int {
                (view is NSPopUpButton ? 1 : 0) + view.subviews.reduce(0) { $0 + popupsOnScreen($1) }
            }
            print("  · \(label)：视图树里挂着 \(popupsOnScreen(hosting)) 只 NSPopUpButton")
            if let dir = ProcessInfo.processInfo.environment["TEXO_COMPOSER_SHOT"] {
                shoot(hosting, to: "\(dir)/composerchurn-\(Int(width)).png", what: label)
            }
            guard popups.count > 0, inDeck > 0 else {
                print("✗ \(label)：那一摞里 \(inDeck) 块、菜单造了 \(popups.count) 只 —— 摆不出来，量不到东西")
                ok = false
                window.orderOut(nil)
                continue
            }

            popups.count = 0
            var costs: [Double] = []
            for tick in 1...bumps {
                guard let flipped = flipper(tick) else { continue }
                let t = CFAbsoluteTimeGetCurrent()
                model.updateForProbe(flipped)
                hosting.layoutSubtreeIfNeeded()
                RunLoop.main.run(mode: .default, before: Date())
                costs.append((CFAbsoluteTimeGetCurrent() - t) * 1000)
            }
            let made = popups.count
            window.orderOut(nil)
            let sorted = costs.sorted()
            print(String(
                format: "  真根 · %@ · 那一摞 %d 块：每条标题事件新造 %.1f 只 NSPopUpButton · 中位 %.2f 毫秒（p95 %.2f）",
                label, inDeck, Double(made) / Double(bumps), sorted[sorted.count / 2],
                sorted[Int(Double(sorted.count) * 0.95)]
            ))
        }
        return ok
    }

    ///
    @MainActor
    final class PopUpInitCounter {
        var count = 0
        private static var shared: PopUpInitCounter?

        static func install() -> PopUpInitCounter {
            if let shared { return shared }
            let counter = PopUpInitCounter()
            shared = counter
            let selector = #selector(NSPopUpButton.init(frame:pullsDown:))
            guard let method = class_getInstanceMethod(NSPopUpButton.self, selector) else {
                return counter
            }
            typealias Original = @convention(c) (AnyObject, Selector, NSRect, Bool) -> AnyObject
            let original = unsafeBitCast(method_getImplementation(method), to: Original.self)
            let replacement: @convention(block) (AnyObject, NSRect, Bool) -> AnyObject = { object, frame, pullsDown in
                MainActor.assumeIsolated { counter.count += 1 }
                return original(object, selector, frame, pullsDown)
            }
            method_setImplementation(method, imp_implementationWithBlock(replacement))
            return counter
        }
    }

    @MainActor
    static func streamScrollCost() -> Bool { TranscriptUpdateProbe.streamCost() }


    @MainActor
    static func textKitShot() -> Bool {
        let model = AgentStreamModel(probeSessionID: "textkitshot")
        model.ingestForProbe(#"{"type":"session_started","seq":1,"agent":"claude","cwd":"/w","capabilities":["prompt"]}"#)
        model.ingestForProbe(#"{"type":"configuration_applied","seq":2,"model":"claude-opus-5"}"#)
        model.ingestForProbe(#"{"type":"user_message","seq":3,"text":"把 /watch 页的爬虫限流改成按并发，改完跑一遍 nginx -t。"}"#)
        model.ingestForProbe(###"{"type":"assistant_delta","seq":4,"item":"m1","text":"先看现在的配置，然后分三步改：\n\n- 把 `limit_req_zone` 换成 `limit_conn_zone`\n- 在 `location /watch` 里加 `limit_conn watch 6`\n- cookie 门放在 `map` 里判断\n\n## 改完的样子\n\n```nginx\nlimit_conn_zone $binary_remote_addr zone=watch:10m;\nlocation /watch {\n    limit_conn watch 6;\n}\n```\n\n有三条路：\n\n1. **换 nginx-extras**：一步到位，但会拉进用不上的东西\n2. 只装 `libnginx-mod-http-limit-conn`，改动最小\n3. 改用 `limit_req` 凑合，不推荐\n\n> 先试第 2 条，装不上再退回第 1 条。"}"###)
        model.ingestForProbe(#"{"type":"tool_requested","seq":5,"call_id":"c1","name":"shell","summary":"nginx -t"}"#)
        model.ingestForProbe(#"{"type":"tool_completed","seq":6,"call_id":"c1","success":false,"output":"nginx: [emerg] unknown directive","display":"nginx: [emerg] unknown directive"}"#)

        let size = NSSize(width: 860, height: 900)
        let hosting = NSHostingView(
            rootView: TranscriptTextViewProbeHost(model: model)
                .frame(width: size.width, height: size.height)
                .background(Color(nsColor: NSColor(calibratedWhite: 0.11, alpha: 1)))
                .preferredColorScheme(.dark)
        )
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = ProbeSupport.OffscreenWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: size.width, height: size.height),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        ProbeSupport.settle(1.2)
        if let scroll = anyScroller(in: hosting), let tv = scroll.documentView as? NSTextView {
            print("  · 行 \(model.rows.count) · 字符 \(tv.textContentStorage?.textStorage?.length ?? -1) · 文档高 \(Int(tv.frame.height)) · 外观 \(tv.effectiveAppearance.name.rawValue)")
        }
        shoot(hosting, to: ProcessInfo.processInfo.environment["TEXO_SHOT"] ?? "/tmp/texo-textkit.png",
              what: "TextKit 2 的对话")
        window.orderOut(nil)
        return true
    }


    ///
    ///
    @MainActor
    static func writeGuardCheck() -> Bool {
        var ok = true
        func check(_ name: String, _ condition: Bool) {
            print(condition ? "✓ \(name)" : "✗ \(name)")
            ok = ok && condition
        }

        let real = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".texo")
        let ws = real.appendingPathComponent("workspaces.json")
        let layout = real.appendingPathComponent("layout.json")
        let before = [ws, layout].map { (try? Data(contentsOf: $0))?.count ?? -1 }
        let stamps = [ws, layout].map {
            (try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate]) as? Date
        }

        WorkspacesStore.save(Workspaces(list: [Workspace(name: "自检写入，不该落盘")]), to: ws)
        SidebarLayoutStore.save(SidebarLayout(), to: layout)

        let after = [ws, layout].map { (try? Data(contentsOf: $0))?.count ?? -1 }
        let stampsAfter = [ws, layout].map {
            (try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate]) as? Date
        }
        check("真实 workspaces.json 一个字节没动（\(before[0]) → \(after[0]) 字节）",
              before[0] == after[0] && stamps[0] == stampsAfter[0])
        check("真实 layout.json 一个字节没动（\(before[1]) → \(after[1]) 字节）",
              before[1] == after[1] && stamps[1] == stampsAfter[1])

        let home = ProbeSupport.claimProbeRoot("writeguard")
        defer { ProbeSupport.releaseProbeRoot(home) }
        let probeWS = home.appendingPathComponent("workspaces.json")
        WorkspacesStore.save(Workspaces(list: [Workspace(name: "自检自己的")]), to: probeWS)
        check("自检 root 里照常写得进去", FileManager.default.fileExists(atPath: probeWS.path))
        return ok
    }


    ///
    @MainActor
    static func wipeGuardCheck() -> Bool {
        var ok = true
        func check(_ name: String, _ condition: Bool) {
            print(condition ? "✓ \(name)" : "✗ \(name)")
            ok = ok && condition
        }
        let home = ProbeSupport.claimProbeRoot("wipeguard")
        defer { ProbeSupport.releaseProbeRoot(home) }
        let url = home.appendingPathComponent("workspaces.json")

        func folders(_ names: [String]) -> SidebarLayout {
            var layout = SidebarLayout()
            for name in names { layout.addFolder(name: name, id: name) }
            return layout
        }
        func saved() -> Int {
            (WorkspacesStore.load(from: url)?.list.first?.layout.folders.count) ?? -1
        }

        let full = Workspaces(list: [Workspace(id: "w", name: "demo", layout: folders(
            (1...16).map { "文件夹\($0)" }
        ))])
        WorkspacesStore.save(full, to: url)
        check("先落一棵 16 个文件夹的树（读回 \(saved()) 个）", saved() == 16)

        WorkspacesStore.save(Workspaces(list: [Workspace(id: "w", name: "demo")]), to: url)
        check("一步清零被挡住，盘上还是 16 个（读回 \(saved()) 个）", saved() == 16)

        WorkspacesStore.save(
            Workspaces(list: [Workspace(id: "w", name: "demo", layout: folders(["文件夹1"]))]), to: url
        )
        check("一个一个删到只剩 1 个，照常写得进（读回 \(saved()) 个）", saved() == 1)

        WorkspacesStore.save(Workspaces(list: [Workspace(id: "w", name: "demo")]), to: url)
        check("最后一个也删掉（1 → 0）不误伤（读回 \(saved()) 个）", saved() == 0)
        return ok
    }


    ///
    @MainActor
    static func stableJSONCheck() -> Bool {
        var ok = true
        func check(_ name: String, _ condition: Bool) {
            print(condition ? "✓ \(name)" : "✗ \(name)")
            ok = ok && condition
        }
        let home = ProbeSupport.claimProbeRoot("stablejson")
        defer { ProbeSupport.releaseProbeRoot(home) }
        let url = home.appendingPathComponent("workspaces.json")

        var layout = SidebarLayout()
        for i in 1...12 { layout.addFolder(name: "分组\(i)", id: "f\(i)") }
        layout.mergedContainers = Set((1...30).map { "c\($0)" })
        layout.suspended = Set((1...30).map { "s\($0)" })
        layout.todo = Set((1...30).map { "t\($0)" })
        layout.rootExternals = Set((1...30).map { "e\($0)" })
        let ws = Workspaces(list: [Workspace(id: "w", name: "demo", layout: layout)])

        var digests = Set<String>()
        for _ in 0..<10 {
            WorkspacesStore.save(ws, to: url)
            let data = (try? Data(contentsOf: url)) ?? Data()
            digests.insert(data.map { String(format: "%02x", $0) }.joined().suffix(32).description)
        }
        check("存十次，字节完全一样（数出 \(digests.count) 种）", digests.count == 1)
        if let raw = try? String(contentsOf: url, encoding: .utf8) {
            for key in ["todo", "suspended", "mergedContainers"] {
                if let r = raw.range(of: "\"\(key)\"") {
                    print("  [json] \(key): " + String(raw[r.lowerBound...].prefix(60)))
                } else {
                    print("  [json] \(key): 整个键都不在 JSON 里")
                }
            }
        }

        let back = WorkspacesStore.load(from: url)?.list.first?.layout
        check("分组一个不少（\(back?.folders.count ?? -1) 个）", back?.folders.count == 12)
        check("mergedContainers 一个不少（\(back?.mergedContainers?.count ?? -1) 个）",
              back?.mergedContainers?.count == 30)
        check("suspended 不少（\(back?.suspended?.count ?? -1)）", back?.suspended?.count == 30)
        check("todo 是迁移字段，读回来本就该是 nil（\(back?.todo == nil ? "是" : "不是")）",
              back?.todo == nil)
        check("rootExternals 不少（\(back?.rootExternals?.count ?? -1)）", back?.rootExternals?.count == 30)

        check("分组的先后没被动（第一个仍是「分组1」）", back?.folders.first?.name == "分组1")
        return ok
    }


    ///
    ///
    @MainActor
    static func eventCoalesceCheck() -> Bool {
        var ok = true
        func check(_ name: String, _ condition: Bool) {
            print(condition ? "✓ \(name)" : "✗ \(name)")
            ok = ok && condition
        }
        let home = ProbeSupport.claimProbeRoot("eventcoalesce")
        defer { ProbeSupport.releaseProbeRoot(home) }

        let counter = RepaintCounter()
        let model = WorkspaceModel()
        model.workspaces = Workspaces(list: [Workspace(id: "w", name: "量合并")])
        var list: [Session] = []
        for i in 0..<120 {
            let json = """
            {"id":"s\(String(format: "%04d", i))","title":"会话 \(i)","kind":"terminal",
             "command":["zsh"],"state":"idle","liveness":"hosted",
             "socket":"/tmp/texo-probe-coalesce-\(i).sock"}
            """
            if let s = try? JSONDecoder().decode(Session.self, from: Data(json.utf8)) { list.append(s) }
        }
        model.ingestForProbe(list)

        let size = NSSize(width: 300, height: 760)
        let hosting = NSHostingView(rootView: CountingSidebar(model: model, counter: counter))
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = ProbeSupport.OffscreenWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: size.width, height: size.height),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        ProbeSupport.settle(0.8)
        defer { window.orderOut(nil) }

        func changed(_ i: Int, _ round: Int) -> Session? {
            guard let raw = list[safe: i] else { return nil }
            let json = """
            {"id":"\(raw.id)","title":"会话 \(i) 改 \(round)","kind":"terminal",
             "command":["zsh"],"state":"idle","liveness":"hosted",
             "socket":"/tmp/texo-probe-coalesce-\(i).sock"}
            """
            return try? JSONDecoder().decode(Session.self, from: Data(json.utf8))
        }

        func runStream(_ n: Int, round: Int, coalesced: Bool) -> Int {
            let (stream, cont) = AsyncStream<Session>.makeStream()
            let drained = Box(false)
            Task { @MainActor in
                for await session in stream {
                    if coalesced { model.enqueueForProbe(session) } else { model.updateForProbe(session) }
                }
                if coalesced { model.flushEventsForProbe() }
                drained.value = true
            }
            ProbeSupport.settle(0.15)
            counter.reset()
            for i in 0..<n { if let s = changed(i, round) { cont.yield(s) } }
            cont.finish()
            _ = ProbeSupport.waitFor(timeout: 2) { drained.value }
            ProbeSupport.settle(0.4)
            hosting.layoutSubtreeIfNeeded()
            return counter.count
        }

        _ = runStream(20, round: 0, coalesced: false)   // Warm up.
        let one = runStream(20, round: 1, coalesced: false)
        let batched = runStream(20, round: 2, coalesced: true)
        print("  一串 20 条事件：逐条应用重画 \(one) 次 · 合并后重画 \(batched) 次")
        check("合并后重画次数更少（\(one) → \(batched)）", batched < one)
        check("逐条那路确实一条一次（\(one) 次 ≥ 10）", one >= 10)

        let titles = Set(model.sessions.compactMap { $0.title })
        check("20 条改动一条没丢（末条标题是「会话 19 改 2」）", titles.contains("会话 19 改 2"))
        check("会话总数没变（\(model.sessions.count) 条）", model.sessions.count == 120)
        return ok
    }

    private struct DeckSlot: View {
        let model: AgentStreamModel
        @ObservedObject var showing: ProbeBox
        let me: String

        var body: some View {
            let visible = showing.value == me
            AgentStreamView(model: model)
                .opacity(visible ? 1 : 0)
                .allowsHitTesting(visible)
                .zIndex(visible ? 1 : 0)
                .onAppear { model.paneGate.setVisible(visible) }
                .onChange(of: visible) { _, now in model.paneGate.setVisible(now) }
        }
    }

    @MainActor
    final class ProbeBox: ObservableObject {
        @Published var value: String
        init(value: String) { self.value = value }
    }

    @MainActor
    private static func inputBoxes(in view: NSView) -> [NSScrollView] {
        var found: [NSScrollView] = []
        func walk(_ v: NSView) {
            if let s = v as? NSScrollView, (s.documentView as? NSTextView)?.isEditable == true {
                found.append(s)
            }
            v.subviews.forEach(walk)
        }
        walk(view)
        return found
    }

    @MainActor
    private static func frontScroller(in view: NSView, excluding other: ObjectIdentifier) -> NSScrollView? {
        var found: [NSScrollView] = []
        func walk(_ v: NSView) {
            if let s = v as? NSScrollView, (s.documentView as? NSTextView)?.isEditable != true {
                found.append(s)
            }
            v.subviews.forEach(walk)
        }
        walk(view)
        return found.first { ObjectIdentifier($0) != other }
    }

    @MainActor
    private static func shoot(_ view: NSView, to path: String, what: String) {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else { return }
        try? data.write(to: URL(fileURLWithPath: path))
        print("  · \(what) 画在 \(path)")
    }


    @MainActor
    private static func anyScroller(in view: NSView) -> NSScrollView? {
        if let s = view as? NSScrollView { return s }
        for sub in view.subviews { if let f = anyScroller(in: sub) { return f } }
        return nil
    }

    ///
    @MainActor
    private static func anyTranscriptScroller(in view: NSView) -> NSScrollView? {
        if !AgentStreamPaneNSView.usesTextKit, let found = transcriptScroller(in: view) { return found }
        var all: [NSScrollView] = []
        func walk(_ v: NSView) {
            if let s = v as? NSScrollView { all.append(s) }
            v.subviews.forEach(walk)
        }
        walk(view)
        return all.first { $0 is TranscriptNativeScrollView && ($0.documentView as? NSTextView)?.isEditable == false }
            ?? all.first { ($0.documentView as? NSTextView)?.isEditable == false }
    }

    @MainActor
    private static func transcriptScroller(in view: NSView) -> NSScrollView? {
        if let scroller = view as? NSScrollView, !(scroller.documentView is NSTextView) {
            return scroller
        }
        for sub in view.subviews {
            if let found = transcriptScroller(in: sub) { return found }
        }
        return nil
    }

    @MainActor
    private static func textView(in view: NSView) -> NSTextView? {
        if let text = view as? NSTextView, text.isEditable { return text }
        for sub in view.subviews {
            if let found = textView(in: sub) { return found }
        }
        return nil
    }

    @MainActor
    private static func claudeQuestionnaireCheck(path: String) -> Bool {
        guard let screen = try? String(contentsOfFile: path, encoding: .utf8),
              let menu = TerminalMenu.parse(screen), menu.questionnaire != nil else { return false }
        let model = AgentStreamModel(probeSessionID: "claude-questionnaire")
        defer { model.detach() }
        var sent: [[String: Any]] = []
        var passed = true
        func check(_ name: String, _ value: Bool) {
            print("\(value ? "PASS" : "FAIL") \(name)"); passed = passed && value
        }
        func feed(_ screen: String, id: String, seq: Int, legacyAsync: Bool = false) {
            var event: [String: Any] = ["type": "user_input_required", "seq": seq, "request_id": id,
                "questions": [], "terminal_interaction": ["kind": "terminal", "title": "Claude Code 需要操作", "screen": screen, "options": [], "controls": legacyAsync ? ["space", "tab", "left", "right"] : ["paste"]]]
            if legacyAsync { event["delivery"] = "async" }
            model.ingestForProbe(String(decoding: try! JSONSerialization.data(withJSONObject: event), as: UTF8.self))
        }
        func focused(_ number: Int, in raw: String? = nil) -> String {
            (raw ?? screen).replacingOccurrences(of: "❯ ", with: "  ")
                .replacingOccurrences(of: "  \(number).", with: "❯ \(number).")
        }
        let questionID = AgentTerminalQuestionnaire.questionID
        let form = AgentQuestionnaireViewModel()
        func submit(_ input: AgentStreamUserInput) {
            guard let response = form.response(input) else { check("form produces a response", false); return }
            model.respond(response, requestID: input.id, menuIdentity: input.terminalMenu?.identity)
        }
        model.ingestForProbe(#"{"seq":1,"type":"session_started","agent":"claude","capabilities":["user_input"]}"#)
        model.captureTerminalInputForProbe { sent.append($0) }
        feed(screen, id: "terminal-one", seq: 2)
        guard let first = model.pendingUserInput, let question = first.questionnaireQuestions.first else { return false }
        form.prepare(first)
        check("tmux uses the existing questionnaire, not a terminal card", first.terminalCard == nil && first.terminalQuestionnaire != nil)
        check("shared questionnaire does not create a phantom tool", !model.messages.contains { $0.role == .tool })
        check("same question model excludes terminal controls", question.options.count == 2 && question.id == questionID)
        check("wrapped explanation remains complete", question.options[0].description == menu.options[0].description)
        check("cursor focus is not a preselected answer", !form.complete(first))
        let cached = try? model.cachedPanelForProbe()
        let restored = AgentStreamModel(probeSessionID: "claude-questionnaire-cache")
        defer { restored.detach() }
        if let cached { try? restored.restorePanelForProbe(cached) }
        check("cached terminal events rebuild the shared question projection", restored.pendingUserInput?.terminalQuestionnaire == first.terminalQuestionnaire && restored.pendingUserInput?.terminalCard == nil)
        form.toggle(question.options[1].label, in: question)
        submit(first)
        check("shared radio selection sends one acknowledged arrow", sent.count == 1 && model.navigatingTerminalMenu)
        feed(focused(2), id: "terminal-two", seq: 3)
        let keys = sent.compactMap { ($0["answers"] as? [String: String])?[questionID] }
        check("only confirmed selection sends Enter", keys == ["上一项（↑）", "继续（Enter）"] && !model.navigatingTerminalMenu)
        feed(screen, id: "terminal-three", seq: 4)
        guard let third = model.pendingUserInput else { return false }
        form.prepare(third)
        form.custom[questionID] = "先出预览链接"
        submit(third)
        let singlePaste = (sent.last?["answers"] as? [String: Any])?[questionID] as? [String: Any]
        check("shared Other field replaces and submits terminal text", singlePaste?["text"] as? String == "先出预览链接" && singlePaste?["submit"] as? Bool == true)
        model.respond(.terminal(.choose("menu:0")), requestID: "terminal-one", menuIdentity: menu.identity)
        check("old card cannot answer a new request", sent.count == 3)
        feed(screen, id: "terminal-four", seq: 5)
        if let input = model.pendingUserInput { form.prepare(input) }
        check("same page redraw preserves the shared form draft", form.custom[questionID] == "先出预览链接" && model.pendingUserInput?.presentationID == first.presentationID)
        model.respond(.terminal(.key(.right)), requestID: "terminal-four", menuIdentity: menu.identity)
        feed(focused(2), id: "terminal-five", seq: 6)
        feed(focused(1), id: "terminal-six", seq: 7)
        let pageKeys = sent.suffix(3).compactMap { ($0["answers"] as? [String: String])?[questionID] }
        check("page navigation leaves text focus before Right", pageKeys == ["上一项（↑）", "上一项（↑）", "向右（→）"])

        // The common checkbox state stays structured, including labels with
        // commas; no adapter may reconstruct selections by splitting text.
        let multi = focused(1).replacingOccurrences(of: "1. 做完直接发布", with: "1. [x] 做完, 直接发布")
            .replacingOccurrences(of: "2. 做完先给我看", with: "2. [ ] 做完先给我看")
            .replacingOccurrences(of: "Enter to select", with: "Space to toggle · Enter to select")
        feed(multi, id: "terminal-multi-one", seq: 8)
        guard let multiInput = model.pendingUserInput, let multiQuestion = multiInput.questionnaireQuestions.first else { return false }
        form.prepare(multiInput)
        check("new page resets custom draft and restores checked answers", form.custom.isEmpty && form.picked[questionID] == ["做完, 直接发布"])
        if case .terminal(.chooseMany(let selected))? = form.response(multiInput) {
            check("comma in an option remains one structured selection", selected == [0])
        } else { check("structured checkbox response", false) }
        form.toggle(multiQuestion.options[0].label, in: multiQuestion)
        form.toggle(multiQuestion.options[1].label, in: multiQuestion)
        let count = sent.count
        submit(multiInput)
        let unchecked = multi.replacingOccurrences(of: "[x]", with: "[ ]")
        feed(unchecked, id: "terminal-multi-two", seq: 9)
        let secondChecked = focused(2, in: unchecked)
        feed(secondChecked, id: "terminal-multi-three", seq: 10)
        feed(secondChecked.replacingOccurrences(of: "2. [ ]", with: "2. [x]"), id: "terminal-multi-four", seq: 11)
        let checkboxKeys = sent.dropFirst(count).compactMap { ($0["answers"] as? [String: String])?[questionID] }
        check("shared multiselect waits for every toggle before Enter", checkboxKeys == ["切换选择（Space）", "下一项（↓）", "切换选择（Space）", "继续（Enter）"])
        form.custom[questionID] = "补充说明"
        if case .terminal(.answerText(let index, let text, let selected))? = form.response(multiInput) {
            check("shared Other field retains multiple selections", index == 2 && text == "补充说明" && selected == [1])
        } else { check("structured custom multi response", false) }
        let changed = screen.replacingOccurrences(of: "公开桶", with: "另一个桶")
        feed(changed, id: "terminal-changed", seq: 12)
        if let input = model.pendingUserInput { form.prepare(input) }
        check("changed question clears picks and draft", form.picked[questionID]?.isEmpty == true && form.custom.isEmpty)
        let ordinaryQuestion = AgentStreamUserInput.Question(id: "q0", header: "普通问答", question: question.question,
            options: question.options, multiSelect: false)
        let ordinary = AgentStreamUserInput(id: "ordinary", callID: "", questions: [ordinaryQuestion])
        form.prepare(ordinary)
        form.toggle(ordinaryQuestion.options[0].label, in: ordinaryQuestion)
        if case .answers(let values)? = form.response(ordinary) {
            check("ordinary questionnaire keeps its existing answer protocol", values == ["q0": ordinaryQuestion.options[0].label])
        } else { check("ordinary questionnaire response", false) }
        let nextPage = multi.replacingOccurrences(of: "3. Type something.", with: "3. [ ] Type something")
            .replacingOccurrences(of: "───────────────────────────────────────────────────────────────────────────\n  4. Chat about this",
            with: "     Next\n───────────────────────────────────────────────────────────────────────────\n  4. Chat about this")
        feed(nextPage, id: "terminal-next-one", seq: 13)
        guard let nextInput = model.pendingUserInput else { return false }
        form.prepare(nextInput)
        check("real multiselect keeps Next out of answer choices", nextInput.terminalCard == nil && nextInput.questionnaireQuestions.first?.options.count == 2 && nextInput.terminalMenu?.questionnaire?.submitIndex == 3)
        let beforeNext = sent.count
        submit(nextInput)
        feed(focused(2, in: nextPage), id: "terminal-next-two", seq: 14)
        feed(focused(3, in: nextPage), id: "terminal-next-three", seq: 15)
        let submitFocus = nextPage.replacingOccurrences(of: "❯ 1.", with: "  1.").replacingOccurrences(of: "     Next", with: "❯ Next")
        feed(submitFocus, id: "terminal-next-four", seq: 16)
        check("checkbox answer reaches Next before Enter", sent.dropFirst(beforeNext).compactMap { ($0["answers"] as? [String: String])?[questionID] } == ["下一项（↓）", "下一项（↓）", "下一项（↓）", "继续（Enter）"])
        let textPage = focused(3, in: nextPage)
        feed(textPage, id: "terminal-text-one", seq: 17)
        guard let textInput = model.pendingUserInput else { return false }
        form.prepare(textInput)
        form.custom[questionID] = "补充结果"
        submit(textInput)
        let paste = (sent.last?["answers"] as? [String: Any])?[questionID] as? [String: Any]
        check("Other uses text-only paste while navigation remains pending", paste?["text"] as? String == "补充结果" && paste?["submit"] as? Bool == false && model.navigatingTerminalMenu)
        let typedPage = textPage.replacingOccurrences(of: "3. [ ] Type something", with: "3. [✓] 补充结果")
        feed(typedPage, id: "terminal-text-two", seq: 18)
        feed(typedPage.replacingOccurrences(of: "❯ 3.", with: "  3.").replacingOccurrences(of: "     Next", with: "❯ Next"), id: "terminal-text-three", seq: 19)
        check("acknowledged Other moves to Next then submits", sent.suffix(2).compactMap { ($0["answers"] as? [String: String])?[questionID] } == ["下一项（↓）", "继续（Enter）"] && !model.navigatingTerminalMenu)
        let review = """
        ───────────────────────────────────────────────────────────────────────────
        ← ☒ Web 形式  ☒ 发布  ✔ Submit →
        Review your answers

         做好之后直接公网发布吗？
           → 做完先给我看
         还需要补充什么？
           → 保留本地预览和完整验证记录。

        Ready to submit your answers?

        ❯ 1. Submit answers
          2. Cancel
        """
        feed(review, id: "terminal-review", seq: 20)
        check("review becomes native choices with full summary and edit action", model.pendingUserInput?.terminalCard?.kind == "menu" && model.pendingUserInput?.terminalMenu?.questionnaireReview == true && model.pendingUserInput?.terminalCard?.controls?.contains("left") == true && model.pendingUserInput?.terminalCard?.screen.contains("保留本地预览和完整验证记录") == true)
        let reviewCount = sent.count
        if let input = model.pendingUserInput {
            model.respond(.terminal(.choose("menu:0")), requestID: input.id, menuIdentity: input.terminalMenu?.identity)
        }
        check("review requires a separate explicit submit", sent.count == reviewCount + 1 && (sent.last?["answers"] as? [String: String])?[questionID] == "继续（Enter）")
        let finalPage = ProcessInfo.processInfo.environment["TEXO_CLAUDE_QUESTIONNAIRE_PAGE"]
        feed(finalPage == "review" ? review : (finalPage == "multi" ? nextPage : screen), id: "terminal-final", seq: 21)
        check("page redraws and answers do not inflate tool history", !model.messages.contains { $0.role == .tool })
        feed(screen, id: "terminal-jsonl-base", seq: 22)
        let enriched: [String: Any] = ["type": "user_input_required", "seq": 23,
            "request_id": "terminal-jsonl", "call_id": "jsonl-call", "questions": [[
                "id": question.id, "header": "JSONL 完整问题", "question": question.question,
                "options": [["label": question.options[0].label, "description": "JSONL 中未截断的完整说明"],
                            ["label": question.options[1].label, "description": "第二个完整说明"]],
                "multi_select": false]],
            "terminal_interaction": ["kind": "terminal", "title": "Claude Code 需要操作", "screen": screen,
                "options": [], "controls": ["paste"]]]
        model.ingestForProbe(String(decoding: try! JSONSerialization.data(withJSONObject: enriched), as: UTF8.self))
        guard let jsonlInput = model.pendingUserInput else { return false }
        form.prepare(jsonlInput)
        check("JSONL replaces folded terminal question content", jsonlInput.questionnaireQuestions.first?.header == "JSONL 完整问题"
            && jsonlInput.questionnaireQuestions.first?.options[0].description == "JSONL 中未截断的完整说明")
        form.toggle(question.options[1].label, in: jsonlInput.questionnaireQuestions[0])
        if case .terminal(.choose("menu:1"))? = form.response(jsonlInput) {
            check("JSONL labels retain terminal option identity", true)
        } else { check("JSONL labels retain terminal option identity", false) }

        // Existing remote bridges send these screens as unknown/async. The
        // answer must consume every focus acknowledgement, including Next.
        feed(nextPage, id: "legacy-one", seq: 24, legacyAsync: true)
        guard let legacyInput = model.pendingUserInput else { return false }
        form.prepare(legacyInput)
        check("old async questionnaire is blocking without requiring a new session", !legacyInput.isAsync && model.asyncUserInputs.isEmpty)
        check("old bridge still keeps unsupported text paste disabled", legacyInput.terminalQuestionnaire?.allowsCustom == false)
        let legacyCount = sent.count
        submit(legacyInput)
        feed(focused(2, in: nextPage), id: "legacy-two", seq: 25, legacyAsync: true)
        feed(focused(3, in: nextPage), id: "legacy-three", seq: 26, legacyAsync: true)
        feed(submitFocus, id: "legacy-four", seq: 27, legacyAsync: true)
        check("old async checkbox acknowledgements reach Next and Enter", sent.dropFirst(legacyCount).compactMap { ($0["answers"] as? [String: String])?[questionID] } == ["下一项（↓）", "下一项（↓）", "下一项（↓）", "继续（Enter）"] && !model.navigatingTerminalMenu && model.pendingUserInput == nil)
        feed(screen, id: "legacy-next-page", seq: 28, legacyAsync: true)
        check("old async next question replaces the completed card", model.pendingUserInput?.id == "legacy-next-page" && model.asyncUserInputs.isEmpty)
        feed(review, id: "legacy-review", seq: 29, legacyAsync: true)
        check("old async review also requires an explicit blocking answer", model.pendingUserInput?.isAsync == false && model.pendingUserInput?.terminalMenu?.questionnaireReview == true && model.asyncUserInputs.isEmpty)
        model.ingestForProbe(#"{"type":"user_input_required","seq":30,"request_id":"unrelated-async","delivery":"async","questions":[{"id":"note","question":"Background question","options":[]}]}"#)
        if let data = try? model.cachedPanelForProbe(),
           var cached = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let reviewInput = cached.removeValue(forKey: "pendingUserInput"),
           let oldQuestion = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(legacyInput)) {
            cached["asyncUserInputs"] = [oldQuestion, reviewInput] + (cached["asyncUserInputs"] as? [Any] ?? [])
            cached["asyncInputSeqs"] = ["legacy-one": 24, "legacy-review": 29, "unrelated-async": 30]
            if let modified = try? JSONSerialization.data(withJSONObject: cached) { try? restored.restorePanelForProbe(modified) }
        }
        check("cache promotes the latest native dialog and removes stale question cards", restored.pendingUserInput?.id == "legacy-review" && restored.pendingUserInput?.isAsync == false && restored.asyncUserInputs.map(\.id) == ["unrelated-async"])
        // Preserve the ordinary async question when the promoted review ends.
        model.ingestForProbe(#"{"type":"user_input_resolved","seq":31,"request_id":"legacy-review"}"#)
        check("terminal resolution preserves unrelated async questions", model.pendingUserInput?.id == "unrelated-async" && model.asyncUserInputs.count == 1)
        feed(nextPage, id: "legacy-final", seq: 32, legacyAsync: true)
        return snapshot(model, defaultPath: "/tmp/texo-claude-questionnaire.png") && passed
    }

    /// Recorded real Claude setup screens, the production model, and the old
    /// bridge key protocol. No credentials or real login attempts are involved.
    @MainActor
    private static func claudeLoginCheck(path: String) -> Bool {
        guard let screen = try? String(contentsOfFile: path, encoding: .utf8),
              let menu = TerminalMenu.parse(screen) else { return false }
        var passed = true
        func check(_ label: String, _ okay: Bool) {
            print("\(okay ? "PASS" : "FAIL") \(label)")
            passed = passed && okay
        }
        func screenAt(_ number: Int) -> String {
            screen.replacingOccurrences(of: "❯ ", with: "  ")
                .replacingOccurrences(of: "   \(number).", with: " ❯ \(number).")
        }
        func event(_ screen: String, id: String, seq: Int, legacy: Bool = false) -> [String: Any] {
            var event: [String: Any] = ["type": "user_input_required", "seq": seq, "request_id": id,
                "questions": [["id": "Claude 需要终端交互", "header": "Claude 终端",
                    "question": "Claude 需要终端交互\n\n" + screen + "\n\n选择按键，或在其他回答中输入文字后发送。", "options": []]]]
            if !legacy { event["terminal_interaction"] = ["kind": "terminal", "title": "Claude Code 需要操作", "screen": screen, "options": []] }
            return event
        }
        func ingest(_ model: AgentStreamModel, _ screen: String, id: String, seq: Int, legacy: Bool = false) {
            model.ingestForProbe(String(decoding: try! JSONSerialization.data(withJSONObject: event(screen, id: id, seq: seq, legacy: legacy)), as: UTF8.self))
        }
        func fresh(_ tag: String) -> AgentStreamModel {
            let model = AgentStreamModel(probeSessionID: tag)
            model.ingestForProbe(#"{"seq":1,"type":"session_started","agent":"claude","capabilities":["user_input"]}"#)
            model.ingestForProbe(#"{"seq":2,"type":"configuration_applied"}"#)
            return model
        }
        for legacy in [false, true] {
            let model = fresh("login-\(legacy)")
            var sent: [[String: Any]] = []
            model.captureTerminalInputForProbe { sent.append($0) }
            ingest(model, screen, id: "terminal-one", seq: 3, legacy: legacy)
            check("native login card from \(legacy ? "legacy questions" : "terminal metadata")", model.pendingUserInput?.terminalCard?.kind == "menu")
            check("no phantom tool", !model.messages.contains { $0.role == .tool })
            let saved = try! model.cachedPanelForProbe()
            let restored = fresh("login-cache")
            try! restored.restorePanelForProbe(saved)
            check("cached menu restored", restored.pendingUserInput?.terminalMenu == menu)
            model.answer(["Claude 需要终端交互": "menu:2"], requestID: "terminal-one", menuIdentity: menu.identity)
            check("first arrow only", sent.count == 1 && model.navigatingTerminalMenu)
            // A dismiss notification and duplicate old screen must not emit another key.
            model.ingestForProbe(#"{"seq":4,"type":"user_input_resolved","request_id":"terminal-one"}"#)
            ingest(model, screen, id: "terminal-one", seq: 5, legacy: legacy)
            check("wait for acknowledged navigation", sent.count == 1 && model.pendingUserInput != nil)
            ingest(model, screenAt(2), id: "terminal-two", seq: 6, legacy: legacy)
            ingest(model, screenAt(3), id: "terminal-three", seq: 7, legacy: legacy)
            let keys = sent.compactMap { ($0["answers"] as? [String: String])?["Claude 需要终端交互"] }
            check("two acknowledged arrows then one Enter", keys == ["下一项（↓）", "下一项（↓）", "继续（Enter）"])
            check("navigation settled", !model.navigatingTerminalMenu && model.pendingUserInput == nil)
            ingest(model, screen, id: "terminal-four", seq: 8, legacy: legacy)
            model.answer(["Claude 需要终端交互": "menu:2"], requestID: "terminal-one", menuIdentity: menu.identity)
            check("stale request ignored", sent.count == 3)
            model.answer(["Claude 需要终端交互": "menu:2"], requestID: "terminal-four", menuIdentity: "other menu")
            check("stale menu identity ignored", sent.count == 3)
            model.answer(["Claude 需要终端交互": "menu:2"])
            ingest(model, "Login screen changed", id: "terminal-five", seq: 9, legacy: legacy)
            check("changed page aborts before Enter", sent.count == 4 && !model.navigatingTerminalMenu)
            ingest(model, screen, id: "terminal-six", seq: 10, legacy: legacy)
            model.answer(["Claude 需要终端交互": "menu:2"])
            model.detach()
            ingest(model, screenAt(2), id: "terminal-seven", seq: 11, legacy: legacy)
            check("disconnect cancels automatic navigation", sent.count == 5 && !model.navigatingTerminalMenu)
        }
        for mode in ["panel_delta", "panel_snapshot"] {
            let model = fresh(mode)
            var sent: [[String: Any]] = []
            model.captureTerminalInputForProbe { sent.append($0) }
            func sync(_ type: String, _ sequence: Int, _ events: [[String: Any]]) {
                var packet: [String: Any] = ["type": type, "version": 1, "epoch": "login", "sequence": sequence, "events": events]
                if type == "panel_snapshot" { packet["state"] = events }
                model.ingestForProbe(String(decoding: try! JSONSerialization.data(withJSONObject: packet), as: UTF8.self))
            }
            sync("panel_snapshot", 3, [event(screen, id: "terminal-one", seq: 3)])
            model.answer(["Claude 需要终端交互": "menu:1"])
            sync(mode, 5, [event(screenAt(2), id: "terminal-two", seq: 4),
                           event("Login page changed", id: "terminal-three", seq: 5)])
            check("\(mode) never confirms an intermediate old screen", sent.count == 1 && !model.navigatingTerminalMenu)
            sync(mode, 6, [event(screen, id: "terminal-four", seq: 6)])
            model.answer(["Claude 需要终端交互": "menu:1"])
            sync(mode, 7, [event(screenAt(2), id: "terminal-five", seq: 7)])
            let keys = sent.compactMap { ($0["answers"] as? [String: String])?["Claude 需要终端交互"] }
            check("\(mode) acknowledges current selection once", keys == ["下一项（↓）", "下一项（↓）", "继续（Enter）"])
        }
        let shot = fresh("login-shot")
        ingest(shot, screen, id: "terminal-shot", seq: 3)
        return snapshot(shot, defaultPath: "/tmp/texo-login-card.png") && passed
    }

    @MainActor
    static func claudeRedrawCheck() -> Bool {
        var passed = true
        func check(_ name: String, _ value: Bool) { print("\(value ? "PASS" : "FAIL") \(name)"); passed = passed && value }
        func feed(_ model: AgentStreamModel, _ object: [String:Any]) { model.ingestForProbe(String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)) }
        func prose(_ model: AgentStreamModel) -> [String] { model.rows.compactMap { if case .assistant(let m) = $0 { return m.text }; return nil } }
        let model = AgentStreamModel(probeSessionID: "claude-redraw")
        let restored = AgentStreamModel(probeSessionID: "claude-redraw-cache")
        defer { model.detach(); restored.detach() }
        feed(model, ["type":"session_started", "seq":1, "agent":"claude"])
        feed(model, ["type":"user_message", "seq":2, "text":"验证页面"])
        feed(model, ["type":"turn_started", "seq":3])
        let original = "While they compile, I'm writing the Playwright verification script."
        feed(model, ["type":"assistant_message", "seq":4, "item":"terminal-source", "tmux_source":"transcript:first", "text":original])
        feed(model, ["type":"tool_requested", "seq":5, "call_id":"tool", "name":"Bash", "summary":"run checks"])
        feed(model, ["type":"assistant_message", "seq":6, "item":"terminal-redraw", "text":original + "\n\nWriting Playwright verification script to evidence dir"])
        check("tool redraw cannot repeat canonical prose plus tool progress", prose(model) == [original])
        feed(model, ["type":"assistant_message", "seq":7, "item":"terminal-progress", "text":"Block until both dev servers are ready · 2s"])
        check("standalone tool progress is not a new assistant reply", prose(model) == [original])
        feed(model, ["type":"assistant_delta", "seq":8, "item":"terminal-source", "text":"\nphantom extension"])
        check("a preview cannot extend an already authoritative item", model.messages.first { $0.id == 4 }?.text == original)
        feed(model, ["type":"assistant_message", "seq":9, "item":"terminal-new-preview", "text":"New reply not yet committed"])
        check("uncommitted post-tool prose waits for the transcript", !prose(model).contains("New reply not yet committed"))
        feed(model, ["type":"assistant_message", "seq":10, "item":"terminal-new-preview", "tmux_source":"transcript:second", "text":"New reply not yet committed"])
        check("the authoritative new reply remains visible", prose(model) == [original, "New reply not yet committed"])
        check("tool redraw raw text and real tools remain in canonical data", model.messages.contains { $0.id == 6 && $0.text.contains("Writing Playwright") } && model.messages.contains { $0.callID == "tool" })
        feed(model, ["type":"user_message", "seq":11, "text":original])
        feed(model, ["type":"turn_started", "seq":12])
        feed(model, ["type":"tool_requested", "seq":13, "call_id":"unreadable", "name":"Bash", "summary":"check"])
        feed(model, ["type":"assistant_message", "seq":14, "item":"terminal-only-screen", "text":original])
        check("a turn without authoritative text waits for JSONL", !model.rows.contains { $0.id == 14 })
        check("identical user text in another turn is retained", model.messages.first { $0.id == 11 }?.text == original)
        feed(model, ["type":"turn_completed", "seq":15])
        feed(model, ["type":"user_message", "seq":16, "text":"检查最终兜底"])
        feed(model, ["type":"turn_started", "seq":17])
        feed(model, ["type":"assistant_message", "seq":18, "item":"terminal-before-tool", "tmux_source":"transcript:third", "text":"Starting analysis"])
        feed(model, ["type":"tool_requested", "seq":19, "call_id":"lost-transcript", "name":"Bash", "summary":"check"])
        feed(model, ["type":"assistant_message", "seq":20, "item":"terminal-final-screen", "text":"Final answer only available from the screen"])
        feed(model, ["type":"turn_completed", "seq":21])
        check("completion cannot promote screen text to a final answer", prose(model).last == "Starting analysis")
        feed(model, ["type":"assistant_message", "seq":22, "item":"terminal-final-authority", "tmux_source":"transcript:late", "text":"Final answer only available from the screen"])
        check("a late final record replaces the screen fallback in presentation", prose(model).filter { $0 == "Final answer only available from the screen" }.count == 1)
        try! restored.restorePanelForProbe(model.cachedPanelForProbe())
        check("cache round trip retains provenance and redraw projection", restored.messages == model.messages && prose(restored) == prose(model))
        feed(model, ["type":"user_message", "seq":23, "text":"保留取消前的部分结果"])
        feed(model, ["type":"turn_started", "seq":24])
        feed(model, ["type":"assistant_message", "seq":25, "item":"terminal-partial-source", "tmux_source":"transcript:partial", "text":"Starting partial work"])
        feed(model, ["type":"tool_requested", "seq":26, "call_id":"partial-tool", "name":"Bash", "summary":"check"])
        feed(model, ["type":"assistant_message", "seq":27, "item":"terminal-partial-preview", "text":"Useful partial screen result"])
        feed(model, ["type":"turn_cancelled", "seq":28])
        check("cancellation preserves committed text without screen prose", prose(model).last == "Starting partial work")
        let replay = AgentStreamModel(probeSessionID: "claude-redraw-snapshot")
        defer { replay.detach() }
        feed(replay, ["type":"panel_snapshot", "version":1, "epoch":"redraw", "sequence":1100,
            "events":[["type":"user_message", "seq":1030, "text":"验证前端"],
                      ["type":"assistant_message", "seq":1050, "item":"terminal-replay-auth", "tmux_source":"transcript:actual", "text":"I'll reuse the relay already on :3001."],
                      ["type":"tool_requested", "seq":1052, "call_id":"replay-tool", "name":"Bash", "summary":"check frontend"],
                      ["type":"assistant_message", "seq":1062, "item":"terminal-replay-copy", "text":"I'll reuse the relay already on :3001.\n\nChecking Playwright and settings route path"],
                      ["type":"assistant_message", "seq":1070, "item":"terminal-replay-progress", "text":"Checking Playwright and settings route path"],
                      ["type":"assistant_message", "seq":1098, "item":"terminal-replay-new", "tmux_source":"transcript:next", "text":"Both dev servers are compiling."]],
            "state":[["type":"session_started", "seq":1, "agent":"claude"], ["type":"turn_started", "seq":1020]]])
        check("snapshot history before session state retains only real replies", prose(replay) == ["I'll reuse the relay already on :3001.", "Both dev servers are compiling."])
        if let path = ProcessInfo.processInfo.environment["TEXO_CLAUDE_PROSE_EVENTS"],
           let data = try? Data(contentsOf: URL(fileURLWithPath:path)),
           let object = try? JSONSerialization.jsonObject(with:data),
           let compact = try? JSONSerialization.data(withJSONObject:object) {
            let actual = AgentStreamModel(probeSessionID:"claude-redraw-recorded")
            defer { actual.detach() }
            actual.ingestForProbe(String(decoding:compact,as:UTF8.self))
            check("recorded old bridge preserves the original repeat frames", actual.messages.filter { $0.terminalPreview == true }.count > 2)
            let synthetic = actual.rows.compactMap { row -> AgentStreamMessage? in if case .assistant(let m) = row { return m }; return nil }.filter { $0.terminalPreview == true }
            check("recorded terminal redraws never appear as assistant rows", synthetic.isEmpty)
            return snapshot(actual, defaultPath:"/tmp/texo-claude-redraw.png") && passed
        }
        return passed
    }

    @MainActor
    static func claudeActivityCheck() -> Bool {
        var passed = true
        func check(_ name: String, _ value: Bool) {
            print("\(value ? "PASS" : "FAIL") \(name)"); passed = passed && value
        }
        func feed(_ model: AgentStreamModel, _ object: [String: Any]) {
            model.ingestForProbe(String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self))
        }
        func cards(_ model: AgentStreamModel) -> [AgentSubtasks] {
            model.rows.compactMap { if case .subtasks(let m) = $0 { return m.subtasks }; return nil }
        }
        func prose(_ model: AgentStreamModel) -> [String] {
            model.rows.compactMap { if case .assistant(let m) = $0 { return m.text }; return nil }
        }
        let model = AgentStreamModel(probeSessionID: "claude-activity")
        let cached = AgentStreamModel(probeSessionID: "claude-activity-cache")
        defer { model.detach(); cached.detach() }
        feed(model, ["type":"session_started", "seq":1, "agent":"claude"])
        feed(model, ["type":"user_message", "seq":2, "text":"检查 PR"])
        feed(model, ["type":"turn_started", "seq":3])
        feed(model, ["type":"assistant_message", "seq":4, "item":"terminal-original", "tmux_source":"transcript:reply", "text":"正在检查代码。"])
        feed(model, ["type":"tool_requested", "seq":5, "call_id":"check", "name":"Bash", "summary":"run checks"])
        let first = "main\n◯ code-review  Reading src/query.py 45s · ↓ 63.4k tokens"
        let latest = "main\n◯ code-review  Checking requirements.txt 1m 15s · ↓ 66.8k tokens"
        feed(model, ["type":"assistant_message", "seq":6, "item":"terminal-frame-a", "text":first])
        check("terminal progress creates a native subtask card", cards(model).count == 1 && cards(model)[0].tasks[0].title == "code-review")
        check("progress is not assistant prose", prose(model) == ["正在检查代码。"])
        feed(model, ["type":"assistant_message", "seq":8, "item":"terminal-frame-b", "text":latest])
        check("new preview IDs update the same subtask card", cards(model).count == 1 && cards(model)[0].tasks[0].result.contains("66.8k"))
        check("latest detail and elapsed time are retained", cards(model)[0].tasks[0].result.contains("Checking requirements.txt") && cards(model)[0].tasks[0].result.contains("1m 15s"))
        feed(model, ["type":"assistant_message", "seq":7, "item":"terminal-frame-old", "text":first])
        check("out-of-order older frames cannot replace newer progress", cards(model)[0].tasks[0].result.contains("66.8k"))
        check("raw terminal frames remain in canonical history", model.messages.filter { $0.terminalActivity == true }.count == 3)
        check("real tools stay in the transcript", model.messages.contains { $0.callID == "check" && $0.tool != nil })
        feed(model, ["type":"assistant_delta", "seq":9, "item":"terminal-delta", "text":"main\n◯ code-review  Checking requirements.txt "])
        feed(model, ["type":"assistant_delta", "seq":10, "item":"terminal-delta", "text":"2m · ↓ 70k tokens"])
        check("split deltas become the same subtask after the full frame arrives", cards(model).count == 1 && cards(model)[0].tasks[0].result.contains("70k"))
        check("activity frames do not leave a phantom streaming assistant", model.messages.filter { $0.terminalActivity == true }.count == 4 && prose(model) == ["正在检查代码。"])
        try! cached.restorePanelForProbe(model.cachedPanelForProbe())
        check("cache restores raw history and native subtask projection", cached.messages == model.messages && cards(cached) == cards(model))
        feed(model, ["type":"assistant_message", "seq":11, "item":"terminal-literal", "tmux_source":"transcript:literal", "text":first])
        check("authoritative Claude text with identical content is preserved", prose(model).contains(first))
        feed(model, ["type":"assistant_message", "seq":12, "item":"ordinary", "text":first])
        check("non-terminal assistant items are preserved", prose(model).filter { $0 == first }.count == 2)
        feed(model, ["type":"assistant_message", "seq":13, "item":"terminal-unknown", "text":"main\n◯ code-review  unknown format"])
        check("unknown terminal layouts remain raw history without reply prose", !prose(model).contains("main\n◯ code-review  unknown format") && model.messages.contains { $0.id == 13 })
        feed(model, ["type":"turn_completed", "seq":14])
        check("turn completion does not invent a successful subtask result", cards(model)[0].tasks[0].status == .unavailable)
        feed(model, ["type":"user_message", "seq":15, "text":"再检查一次"])
        feed(model, ["type":"turn_started", "seq":16])
        feed(model, ["type":"assistant_message", "seq":17, "item":"terminal-next", "text":first])
        check("another user turn gets its own subtask card", cards(model).count == 2)
        feed(model, ["type":"turn_cancelled", "seq":18])
        check("cancelled turn settles its subtask as interrupted", cards(model).last?.tasks[0].status == .interrupted)
        feed(model, ["type":"user_message", "seq":19, "text":first])
        check("user-pasted progress is preserved", model.messages.last?.role == .user && model.messages.last?.text == first)
        feed(model, ["type":"session_started", "seq":20, "agent":"codex"])
        feed(model, ["type":"assistant_message", "seq":21, "item":"terminal-other", "text":first])
        check("other agents are unaffected", prose(model).last == first)
        feed(model, ["type":"session_started", "seq":22, "agent":"claude"])
        feed(model, ["type":"subagent_progress", "seq":23, "parent_call":"native-progress", "index":0, "task":"code-review", "progress":"Reading src/query.py\n\n45s · ↓ 63.4k tokens"])
        feed(model, ["type":"subagent_progress", "seq":24, "parent_call":"native-progress", "index":0, "task":"code-review", "progress":"Checking requirements.txt\n\n1m · ↓ 66k tokens"])
        let native = cards(model).filter { $0.parentCall == "native-progress" }
        check("new bridge progress events update one native subtask", native.count == 1 && native[0].tasks.count == 1 && native[0].tasks[0].status == .running)
        check("new bridge progress retains its latest detail and metrics", native.first?.tasks[0].result.contains("66k") == true)
        feed(model, ["type":"subagent_completed", "seq":25, "parent_call":"native-progress", "index":0, "result":["ok":true, "answer":"实际子任务结果"]])
        check("only an authoritative child result marks completion", cards(model).first { $0.parentCall == "native-progress" }?.tasks[0].status == .completed)
        let late = AgentStreamModel(probeSessionID: "claude-activity-late")
        defer { late.detach() }
        feed(late, ["type":"assistant_message", "seq":3, "item":"terminal-late", "text":first])
        feed(late, ["type":"assistant_message", "seq":4, "item":"terminal-late-literal", "tmux_source":"transcript:literal", "text":first])
        check("unidentified agent does not guess a subtask", cards(late).isEmpty)
        feed(late, ["type":"session_started", "seq":1, "agent":"claude"])
        check("late Claude identity converts only proven terminal previews", cards(late).count == 1 && prose(late) == [first])
        let snapshotModel = AgentStreamModel(probeSessionID: "claude-activity-snapshot")
        defer { snapshotModel.detach() }
        let envelope: [String:Any] = ["type":"panel_snapshot", "version":1, "epoch":"activity", "sequence":100,
            "events":[["type":"user_message", "seq":2, "text":"检查代码"],
                      ["type":"turn_started", "seq":3],
                      ["type":"assistant_message", "seq":4, "item":"terminal-source", "tmux_source":"transcript:source", "text":"正在检查。"],
                      ["type":"tool_requested", "seq":5, "call_id":"tool", "name":"Bash", "summary":"check"],
                      ["type":"assistant_message", "seq":6, "item":"terminal-old-one", "text":first],
                      ["type":"assistant_message", "seq":7, "item":"terminal-old-two", "text":latest]],
            "state":[["type":"session_started", "seq":1, "agent":"claude"], ["type":"turn_completed", "seq":100]]]
        feed(snapshotModel, envelope)
        check("snapshot state identifies Claude before projecting old history", snapshotModel.messages.filter { $0.terminalActivity == true }.count == 2 && cards(snapshotModel).count == 1)
        check("snapshot installation preserves the latest subtask and settled state", cards(snapshotModel).first?.tasks[0].result.contains("66.8k") == true && cards(snapshotModel).first?.tasks[0].status == .unavailable)
        try! cached.restorePanelForProbe(snapshotModel.cachedPanelForProbe())
        check("snapshot-derived subtask survives another cache round trip", cards(cached) == cards(snapshotModel) && cached.messages == snapshotModel.messages)
        let browser = AgentStreamModel(probeSessionID: "claude-browser-setup")
        let browserCache = AgentStreamModel(probeSessionID: "claude-browser-cache")
        defer { browser.detach(); browserCache.detach() }
        var sent: [[String: Any]] = []
        browser.captureTerminalInputForProbe { sent.append($0) }
        feed(browser, ["type":"session_started", "seq":1, "agent":"claude", "capabilities":["user_input"]])
        feed(browser, ["type":"configuration_applied", "seq":2])
        feed(browser, ["type":"turn_started", "seq":3, "timestamp_ms":Date().addingTimeInterval(-100).timeIntervalSince1970 * 1000])
        let started = browser.turnStartedAt
        let initializing = "⏺ Skill(claude-in-chrome)\n  ⎿  Initializing…"
        let chrome = """
        Claude wants to use your browser

        This task could use your Chrome browser. The Claude in Chrome extension lets Claude navigate sites, click buttons, and fill forms in your existing session.

            Install extension  Opens the install page in Chrome
          ❯ Not now            Continue without browser tools
            Don't ask again    Revisit anytime with /chrome
        """
        func terminalEvent(_ screen: String, _ id: String, _ seq: Int) -> [String: Any] {
            ["type":"user_input_required", "seq":seq, "request_id":id, "delivery":"async", "questions":[],
             "terminal_interaction":["kind":"terminal", "title":"Claude 终端（状态未识别）", "screen":screen, "options":[]]]
        }
        feed(browser, terminalEvent(initializing, "terminal-init", 4))
        check("initializing is running without an actionable terminal card", browser.pendingUserInput == nil && browser.asyncUserInputs.isEmpty && browser.busy)
        feed(browser, terminalEvent(chrome, "terminal-browser-one", 5))
        check("old async browser menu is a blocking native choice", browser.pendingUserInput?.terminalMenu?.browserSetup == true && browser.pendingUserInput?.isAsync == false)
        check("browser choice preserves scope and sends nothing automatically", browser.pendingUserInput?.terminalCard?.screen.contains("fill forms in your existing session") == true && sent.isEmpty)
        if let input = browser.pendingUserInput { browser.respond(.terminal(.choose("menu:0")), requestID: input.id, menuIdentity: input.terminalMenu?.identity) }
        check("browser choice sends one arrow before confirmation", sent.count == 1 && (sent[0]["answers"] as? [String:String])?["Claude 需要终端交互"] == "上一项（↑）")
        let chromeFocused = chrome.replacingOccurrences(of: "  ❯ Not now", with: "    Not now").replacingOccurrences(of: "    Install extension", with: "  ❯ Install extension")
        feed(browser, terminalEvent(chromeFocused, "terminal-browser-two", 6))
        check("only acknowledged browser focus permits Enter", sent.count == 2 && (sent[1]["answers"] as? [String:String])?["Claude 需要终端交互"] == "继续（Enter）")
        feed(browser, ["type":"user_input_resolved", "seq":7, "request_id":"terminal-browser-two"])
        feed(browser, ["type":"protocol_error", "seq":8, "message":ClaudeTerminalActivity.pageChangedMessage])
        check("replaced terminal page is not a failed model turn", browser.busy && browser.error == nil && !browser.messages.contains { $0.role == .error })
        feed(browser, ["type":"turn_started", "seq":9, "timestamp_ms":Date().timeIntervalSince1970 * 1000])
        check("old bridge recovery cannot reset the active turn timer", browser.turnStartedAt == started && browser.busy)
        feed(browser, terminalEvent(chrome, "terminal-browser-current", 10))
        check("replacement browser card stays actionable without retrying a choice", browser.pendingUserInput?.id == "terminal-browser-current" && sent.count == 2)
        let recovery = AgentStreamModel(probeSessionID: "claude-browser-recovery-snapshot")
        defer { recovery.detach() }
        let originalStart = Date().addingTimeInterval(-100).timeIntervalSince1970 * 1000
        let repeatedStart: [String:Any] = ["type":"turn_started", "seq":9, "timestamp_ms":Date().timeIntervalSince1970 * 1000]
        feed(recovery, ["type":"panel_snapshot", "version":1, "epoch":"recovery", "sequence":10,
            "events":[["type":"turn_started", "seq":3, "timestamp_ms":originalStart],
                      ["type":"protocol_error", "seq":8, "message":ClaudeTerminalActivity.pageChangedMessage], repeatedStart,
                      terminalEvent(chrome, "terminal-browser-current", 10)],
            "state":[["type":"session_started", "seq":1, "agent":"claude"], repeatedStart, terminalEvent(chrome, "terminal-browser-current", 10)]])
        check("snapshot state cannot replay a recovered start to reset the timer", recovery.turnStartedAt.map { abs($0.timeIntervalSince1970 * 1000 - originalStart) < 1 } == true && recovery.pendingUserInput?.terminalMenu?.browserSetup == true && recovery.error == nil)
        try! browserCache.restorePanelForProbe(browser.cachedPanelForProbe())
        check("native browser menu survives cache restore", browserCache.pendingUserInput?.terminalMenu == browser.pendingUserInput?.terminalMenu)
        var legacy = try! JSONSerialization.jsonObject(with: browser.cachedPanelForProbe()) as! [String:Any]
        var legacyMessages = legacy["messages"] as! [[String:Any]]
        legacyMessages.append(try! JSONSerialization.jsonObject(with: JSONEncoder().encode(AgentStreamMessage(id: 8, role: .error, text: ClaudeTerminalActivity.pageChangedMessage))) as! [String:Any])
        legacy["messages"] = legacyMessages; legacy["error"] = ClaudeTerminalActivity.pageChangedMessage
        let oldInit = AgentStreamUserInput(id: "terminal-init-cached", callID: "", questions: [], terminalInteraction: .init(kind:"terminal", title:"Claude", screen:initializing, options:[]), delivery:"async")
        legacy["asyncUserInputs"] = [try! JSONSerialization.jsonObject(with: JSONEncoder().encode(oldInit))]
        try! browserCache.restorePanelForProbe(JSONSerialization.data(withJSONObject: legacy))
        check("old caches drop replaced-page errors and initializing controls", browserCache.error == nil && browserCache.asyncUserInputs.isEmpty && !browserCache.messages.contains { $0.role == .error })
        feed(browser, ["type":"protocol_error", "seq":11, "message":"真实协议失败"])
        check("unrelated protocol errors still report failure", !browser.busy && browser.error == "真实协议失败")
        if let path = ProcessInfo.processInfo.environment["TEXO_CLAUDE_BROWSER_EVENTS"],
           let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
           let envelope = try? JSONSerialization.jsonObject(with: data) as? [String:Any],
           let events = envelope["events"] as? [[String:Any]],
           var captured = events.first(where: { ($0["terminal_interaction"] as? [String:Any])?["screen"] as? String != nil && (($0["terminal_interaction"] as? [String:Any])?["screen"] as? String)?.contains("Claude wants to use your browser") == true }) {
            let actual = AgentStreamModel(probeSessionID: "claude-browser-real")
            defer { actual.detach() }
            feed(actual, ["type":"session_started", "seq":1, "agent":"claude", "capabilities":["user_input"]])
            feed(actual, ["type":"turn_started", "seq":2])
            captured["seq"] = 3
            feed(actual, captured)
            let actualReplay = AgentStreamModel(probeSessionID: "claude-browser-real-replay")
            defer { actualReplay.detach() }
            feed(actualReplay, envelope)
            let firstStart = events.first { $0["type"] as? String == "turn_started" }?["timestamp_ms"] as? Double
            check("recorded browser recovery preserves the original turn timer after snapshot restore", actualReplay.busy && actualReplay.error == nil && firstStart.map { start in actualReplay.turnStartedAt.map { abs($0.timeIntervalSince1970 * 1000 - start) < 1 } == true } == true)
            check("captured old remote browser page becomes native", actual.pendingUserInput?.terminalMenu?.browserSetup == true && actual.pendingUserInput?.isAsync == false)
            check("captured browser description and observed Not now selection survive", actual.pendingUserInput?.terminalCard?.screen.contains("fill forms in your existing session") == true && actual.pendingUserInput?.terminalMenu?.selected == 1)
            return snapshot(actual, defaultPath: "/tmp/texo-claude-browser-native.png") && passed
        }
        if let path = ProcessInfo.processInfo.environment["TEXO_CLAUDE_ACTIVITY_EVENTS"],
           let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
           let object = try? JSONSerialization.jsonObject(with: data),
           let compact = try? JSONSerialization.data(withJSONObject: object) {
            let actual = AgentStreamModel(probeSessionID: "claude-activity-real")
            defer { actual.detach() }
            actual.ingestForProbe(String(decoding: compact, as: UTF8.self))
            check("captured old remote bridge replays multiple raw frames", actual.messages.filter { $0.terminalActivity == true }.count > 1)
            check("captured remote progress projects as one native subtask", cards(actual).count == 1 && !prose(actual).contains { ClaudeTerminalActivity.matches($0) })
            if let row = actual.rows.first(where: { if case .subtasks = $0 { return true }; return false }) { actual.toggleSubtasks(row.id) }
            return snapshot(actual, defaultPath: "/tmp/texo-claude-activity.png") && passed
        }
        return passed
    }

    @MainActor
    static func codexBrowserActivityCheck() -> Bool {
        var passed = true
        func check(_ name: String, _ value: Bool) {
            print("\(value ? "PASS" : "FAIL") \(name)"); passed = passed && value
        }
        func feed(_ model: AgentStreamModel, _ event: [String: Any]) {
            model.ingestForProbe(String(decoding: try! JSONSerialization.data(withJSONObject: event), as: UTF8.self))
        }
        func activities(_ model: AgentStreamModel) -> [String] {
            model.snapshots.compactMap { if case .browserActivity(let title) = $0.kind { return title }; return nil }
        }
        func rawShown(_ model: AgentStreamModel) -> Bool {
            model.snapshots.contains {
                switch $0.kind {
                case .assistant(let m), .user(let m): m.text.contains("::browser-complete") && !m.text.contains("`")
                case .notice(let text): text.contains("::browser-complete")
                default: false
                }
            }
        }
        let raw = #"::browser-complete{title="Opened symbol management editor"}"#
        let title = "Opened symbol management editor"
        let model = AgentStreamModel(probeSessionID: "codex-browser")
        let restored = AgentStreamModel(probeSessionID: "codex-browser-cache")
        let replay = AgentStreamModel(probeSessionID: "codex-browser-replay")
        defer { model.detach(); restored.detach(); replay.detach() }
        feed(model, ["type":"session_started", "seq":1, "agent":"codex", "capabilities":["prompt"]])
        feed(model, ["type":"user_message", "seq":2, "text":"打开符号管理编辑器"])
        feed(model, ["type":"turn_started", "seq":3])
        feed(model, ["type":"assistant_message", "seq":4, "item":"c1", "phase":"commentary", "text":raw])
        check("截图样例画成一行浏览器活动", activities(model) == [title] && !rawShown(model))
        check("原文保留在消息里", model.messages.last?.text == raw && model.messages.last?.browserActivity == title)
        check("浏览器活动不结束 Agent 回合", model.busy)

        feed(model, ["type":"assistant_delta", "seq":5, "item":"c2", "text":#"::browser-complete{title="Clicked "#])
        feed(model, ["type":"assistant_delta", "seq":6, "item":"c2", "text":#"Save"}"#])
        feed(model, ["type":"assistant_message", "seq":7, "item":"c2", "phase":"commentary", "text":#"::browser-complete{title="Clicked Save"}"#])
        check("流过的分片就地收尾，不多一行", activities(model) == [title, "Clicked Save"] && model.messages.count == 3 && !rawShown(model))
        check("就地收尾沿用首个分片的位置", model.messages.last?.id == 5)
        feed(model, ["type":"assistant_delta", "seq":8, "item":"c2", "text":"::browser-complete"])
        feed(model, ["type":"assistant_message", "seq":9, "item":"c2", "phase":"commentary", "text":#"::browser-complete{title="Clicked Save"}"#])
        feed(model, ["type":"assistant_message", "seq":4, "item":"c1", "phase":"commentary", "text":raw])
        check("迟到分片、重复全文和同序号重放都不重复、不闪原文", activities(model) == [title, "Clicked Save"] && model.messages.count == 3 && !rawShown(model))

        let legacyRaw = #"::browser-complete{title="Located remote Claude session"}"#
        let legacyTitle = "Located remote Claude session"
        feed(model, ["type":"assistant_message", "seq":10, "item":"msg_0a1b", "text":legacyRaw])
        check("旧版无 phase 的 Codex 记录收成浏览器活动", activities(model) == [title, "Clicked Save", legacyTitle] && !rawShown(model))

        let negatives: [[String: Any]] = [
            ["type":"assistant_message", "seq":11, "item":"f1", "phase":"final_answer", "text":raw],
            ["type":"assistant_message", "seq":12, "item":"q1", "text":"`\(raw)`"],
            ["type":"assistant_message", "seq":13, "item":"q2", "text":"```\n\(raw)\n```"],
            ["type":"assistant_message", "seq":14, "item":"e1", "phase":"commentary", "text":#"::browser-complete{title=""}"#],
            ["type":"assistant_message", "seq":15, "item":"m1", "text":#"::browser-complete{title="x""#],
            ["type":"assistant_message", "seq":16, "item":"p1", "text":"看到页面上写着 \(raw)"],
            ["type":"user_message", "seq":17, "text":legacyRaw],
        ]
        for event in negatives { feed(model, event) }
        let plain = model.messages.suffix(negatives.count)
        check("final answer、行内/围栏代码、空标题、畸形、正文引用、用户原文仍按原消息呈现",
              activities(model).count == 3 && plain.allSatisfy { $0.browserActivity == nil && $0.role != .notice }
              && plain.first?.text == raw && plain.first?.phase == "final_answer" && plain.last?.text == legacyRaw)

        let other = AgentStreamModel(probeSessionID: "codex-browser-other-agent")
        defer { other.detach() }
        feed(other, ["type":"session_started", "seq":1, "agent":"claude", "capabilities":["prompt"]])
        feed(other, ["type":"assistant_message", "seq":2, "item":"a1", "text":legacyRaw])
        check("其他 Agent 的同文仍是正文", activities(other).isEmpty && other.messages.last?.role == .assistant)
        feed(other, ["type":"assistant_message", "seq":3, "item":"a2", "phase":"commentary", "text":raw])
        feed(other, ["type":"session_started", "seq":4, "agent":"claude"])
        check("已知非 Codex 带 phase=commentary 也保留原文", activities(other).isEmpty
              && other.messages.last?.role == .assistant && other.messages.last?.text == raw)

        let unknown = AgentStreamModel(probeSessionID: "codex-browser-unknown")
        defer { unknown.detach() }
        feed(unknown, ["type":"assistant_message", "seq":1, "item":"c1", "phase":"commentary", "text":raw])
        feed(unknown, ["type":"assistant_message", "seq":2, "item":"a1", "phase":"final_answer", "text":raw])
        check("身份未知时先保留原文", activities(unknown).isEmpty && unknown.messages.allSatisfy { $0.role == .assistant })
        feed(unknown, ["type":"session_started", "seq":3, "agent":"codex"])
        check("确认 Codex 后回补 commentary，final answer 不动", activities(unknown) == [title]
              && unknown.messages.last?.role == .assistant && unknown.messages.last?.phase == "final_answer")

        try! restored.restorePanelForProbe(model.cachedPanelForProbe())
        check("缓存恢复保持同样的行", restored.messages == model.messages && activities(restored) == activities(model))
        var cache = try! JSONSerialization.jsonObject(with: model.cachedPanelForProbe()) as! [String: Any]
        var rows = cache["messages"] as! [[String: Any]]
        if let index = rows.firstIndex(where: { ($0["text"] as? String) == legacyRaw && $0["browserActivity"] != nil }) {
            rows[index]["role"] = rows.first { ($0["text"] as? String) == raw && $0["phase"] as? String == "final_answer" }?["role"]
            rows[index].removeValue(forKey: "browserActivity")
        }
        cache["messages"] = rows
        try! restored.restorePanelForProbe(JSONSerialization.data(withJSONObject: cache))
        check("旧缓存的无 phase 记录重开即是浏览器活动，显式 final answer 不动",
              activities(restored) == [title, "Clicked Save", legacyTitle]
              && !restored.messages.contains { $0.role == .assistant && $0.text == legacyRaw }
              && restored.messages.contains { $0.phase == "final_answer" && $0.text == raw && $0.role == .assistant })

        let late = AgentStreamModel(probeSessionID: "codex-browser-late")
        defer { late.detach() }
        feed(late, ["type":"assistant_message", "seq":1, "item":"msg_late", "text":legacyRaw])
        feed(late, ["type":"session_started", "seq":2, "agent":"codex"])
        check("会话身份迟到也补正旧记录", activities(late) == [legacyTitle])

        let events: [[String: Any]] = [
            ["type":"user_message", "seq":2, "text":"打开符号管理编辑器"],
            ["type":"turn_started", "seq":3],
            ["type":"assistant_delta", "seq":4, "item":"msg_legacy", "text":#"::browser-complete{title="Located "#],
            ["type":"assistant_message", "seq":5, "item":"msg_legacy", "text":legacyRaw],
            ["type":"assistant_message", "seq":6, "item":"c1", "phase":"commentary", "text":raw],
            ["type":"assistant_message", "seq":7, "item":"a1", "phase":"final_answer", "text":"已经打开。"],
            ["type":"turn_completed", "seq":8],
        ]
        let page: [String: Any] = ["type":"panel_snapshot", "version":1, "epoch":"codex-browser", "sequence":8,
            "events":events, "state":[["type":"session_started", "seq":1, "agent":"codex"]]]
        feed(replay, page)
        feed(replay, page)
        check("快照回放（含旧版无 phase 形状）只有对应行且不闪原文",
              activities(replay) == [legacyTitle, title] && !rawShown(replay) && !replay.busy)

        feed(model, ["type":"turn_completed", "seq":18])
        check("回合仍由 turn_completed 结束", !model.busy)
        let shot = AgentStreamModel(probeSessionID: "codex-browser-shot")
        defer { shot.detach() }
        for event: [String: Any] in [
            ["type":"session_started", "seq":1, "agent":"codex", "capabilities":["prompt"]],
            ["type":"user_message", "seq":2, "text":"打开符号管理编辑器，看看能不能新建符号"],
            ["type":"turn_started", "seq":3],
            ["type":"assistant_message", "seq":4, "item":"m0", "phase":"commentary", "text":"我先在浏览器里打开编辑器。"],
            ["type":"assistant_message", "seq":5, "item":"c1", "phase":"commentary", "text":raw],
            ["type":"assistant_message", "seq":6, "item":"a1", "phase":"final_answer", "text":"编辑器已经打开，可以新建符号。原始指令示例：`\(raw)`"],
            ["type":"turn_completed", "seq":7],
        ] { feed(shot, event) }
        return snapshot(shot, defaultPath: "/tmp/texo-codex-browser.png") && passed
    }

    @MainActor
    private static func claudeCompactionCheck() -> Bool {
        var passed = true
        func check(_ name: String, _ value: Bool) {
            print("\(value ? "PASS" : "FAIL") \(name)"); passed = passed && value
        }
        func feed(_ model: AgentStreamModel, _ event: [String: Any]) {
            model.ingestForProbe(String(decoding: try! JSONSerialization.data(withJSONObject: event), as: UTF8.self))
        }
        let raw = "This session is being continued from a previous conversation that ran out of context. The summary below covers the earlier portion of the conversation.\n\n<system-reminder>\n<tools-used-before-summary>Bash, Read</tools-used-before-summary>\n</system-reminder>\nSummary:\n1. Primary Request and Intent:\n- 修复并发布游戏。"
        let model = AgentStreamModel(probeSessionID: "claude-compaction")
        let restored = AgentStreamModel(probeSessionID: "claude-compaction-cache")
        defer { model.detach(); restored.detach() }
        feed(model, ["type":"session_started", "seq":1, "agent":"claude", "capabilities":["prompt"]])
        feed(model, ["type":"user_message", "seq":2, "text":"修正游戏里人物的姿势"])
        feed(model, ["type":"turn_started", "seq":3])
        feed(model, ["type":"assistant_delta", "seq":4, "item":"reply", "text":"已经修正姿势，"])
        let delivery: [String: Any] = ["type":"user_message", "seq":5, "tmux_source":"transcript:summary", "text":raw]
        feed(model, delivery)
        check("旧摘要显示成一行通知", model.messages.last?.role == .notice && model.messages.last?.text == ClaudeContextCompaction.message)
        check("摘要不结束正在进行的轮次", model.busy)
        check("内部摘要不进入显示投影", !model.snapshots.description.contains("<system-reminder>") && !model.snapshots.description.contains("Primary Request"))
        check("复用普通通知样式", model.snapshots.contains { if case .notice(let text) = $0.kind { return text == ClaudeContextCompaction.message }; return false })
        feed(model, delivery)
        check("重复回放不增加行", model.messages.count == 3)
        feed(model, ["type":"assistant_delta", "seq":6, "item":"reply", "text":"发布已完成。"])
        check("摘要不切断助手流", model.messages.filter { $0.role == .assistant }.map(\.text) == ["已经修正姿势，发布已完成。"])
        feed(model, ["type":"turn_completed", "seq":7])
        feed(model, ["type":"notice", "seq":8, "message":ClaudeContextCompaction.message])
        check("新版通知在空闲时不启动轮次", !model.busy && model.messages.last?.role == .notice)
        try! restored.restorePanelForProbe(model.cachedPanelForProbe())
        check("缓存恢复保持行与状态", restored.messages == model.messages && !restored.busy)
        var cache = try! JSONSerialization.jsonObject(with: model.cachedPanelForProbe()) as! [String: Any]
        var rows = cache["messages"] as! [[String: Any]]
        rows[2]["role"] = rows[0]["role"]; rows[2]["text"] = raw
        cache["messages"] = rows
        try! restored.restorePanelForProbe(JSONSerialization.data(withJSONObject: cache))
        check("旧缓存摘要保留行标识并转换", restored.messages[2].id == 5 && restored.messages[2].role == .notice && restored.messages[2].text == ClaudeContextCompaction.message)
        let rendered = snapshot(model, defaultPath: "/tmp/texo-claude-compaction.png")
        feed(model, ["type":"user_message", "seq":9, "text":"解释这段内容：\n" + raw])
        check("用户引用摘要保留原文", model.messages.last?.role == .user && model.messages.last?.text.contains("Summary:") == true)
        feed(model, ["type":"user_message", "seq":10, "text":raw])
        check("用户主动粘贴完整封套保留", model.messages.last?.role == .user)
        try! restored.restorePanelForProbe(model.cachedPanelForProbe())
        check("主动粘贴在重开后仍是用户消息", restored.messages.last?.role == .user && restored.messages.last?.text == raw)
        feed(model, ["type":"user_message", "seq":11, "tmux_source":"transcript:file", "text":raw,
            "files":[["id":"file", "name":"summary.txt", "mime":"text/plain"]]])
        check("带附件的消息保留", model.messages.last?.role == .user && model.messages.last?.files?.count == 1)
        feed(model, ["type":"session_started", "seq":12, "agent":"codex"])
        feed(model, ["type":"user_message", "seq":13, "tmux_source":"transcript:other", "text":raw])
        check("其他 Agent 的内容保持原样", model.messages.last?.role == .user)
        let late = AgentStreamModel(probeSessionID: "claude-compaction-late-session")
        defer { late.detach() }
        feed(late, ["type":"user_message", "seq":1, "tmux_source":"transcript:summary", "text":raw])
        feed(late, ["type":"session_started", "seq":2, "agent":"claude"])
        check("迟到的会话身份仍校正历史", late.messages.first?.role == .notice)
        return rendered && passed
    }

    @MainActor
    private static func claudeTaskNotificationCheck() -> Bool {
        var passed = true
        func check(_ name: String, _ value: Bool) {
            print("\(value ? "PASS" : "FAIL") \(name)"); passed = passed && value
        }
        func feed(_ model: AgentStreamModel, _ event: [String: Any]) {
            model.ingestForProbe(String(decoding: try! JSONSerialization.data(withJSONObject: event), as: UTF8.self))
        }
        func card(_ model: AgentStreamModel, _ id: UInt64) -> TranscriptRowSnapshot.Notification? {
            guard let row = model.snapshots.first(where: { $0.id == id }), case .notification(let card) = row.kind else { return nil }
            return card
        }
        let summary = ProcessInfo.processInfo.environment["TEXO_NOTIFICATION_LONG"] == "1"
            ? String(repeating: "完整保留任务通知的所有内容，自动换行，不需要点击展开。", count: 8) + "\n最后一行：全部内容已送达。"
            : "Background command \"Wait for the episode 3 render to finish, then check the output video\" completed (exit code 0)"
        let raw = "<task-notification>\n<task-id>bfb2gl6b6</task-id>\n<tool-use-id>toolu_01RqDpA3LB6z2zker7niWca9</tool-use-id>\n<output-file>/tmp/claude-0/-root/tasks/bfb2gl6b6.output</output-file>\n<status>completed</status>\n<summary>\(summary)</summary>\n</task-notification>"
        let model = AgentStreamModel(probeSessionID: "claude-task-notification")
        defer { model.detach() }
        feed(model, ["type":"session_started", "seq":1, "agent":"claude", "capabilities":["prompt"]])
        feed(model, ["type":"user_message", "seq":2, "text":"/usage"])
        feed(model, ["type":"turn_started", "seq":3])
        feed(model, ["type":"assistant_delta", "seq":4, "item":"reply", "text":"《心声》第 3 集"])
        let delivery: [String: Any] = ["type":"user_message", "seq":5, "tmux_source":"transcript:task", "text":raw]
        feed(model, delivery)
        check("旧桥接通知显示为 notice", model.messages.last?.role == .notice)
        check("默认卡片直接携带完整通知", card(model, 5)?.summary == summary && card(model, 5)?.title == "后台任务已完成")
        check("后台完成不结束前台 turn", model.busy)
        check("任务 XML 和内部路径不进入展示文本", !model.snapshots.description.contains("<task-notification>") && !model.snapshots.description.contains("/tmp/claude-0"))
        feed(model, delivery)
        check("重复回放不重复通知", model.messages.count == 3)
        feed(model, ["type":"assistant_delta", "seq":6, "item":"reply", "text":"已渲染完成。"])
        check("通知不打断已有流式回复", model.messages.filter { $0.role == .assistant }.map(\.text) == ["《心声》第 3 集已渲染完成。"])
        feed(model, ["type":"notice", "seq":7, "message":"后台任务失败：输出检查失败", "status":"failed", "summary":"输出检查失败\n校验结果未达到预期。"])
        check("结构化失败通知直接显示全部多行内容", card(model, 7)?.isFailure == true && card(model, 7)?.summary == "输出检查失败\n校验结果未达到预期。")
        let projection = card(model, 5)!
        func cardImage(_ projection: TranscriptRowSnapshot.Notification, width: CGFloat) -> NSImage? {
            let renderer = ImageRenderer(content: AgentTaskNotificationView(notification: projection, style: .current)
                .background(AgentPaneStyle.current.canvas)
                .preferredColorScheme(.dark))
            renderer.proposedSize = ProposedViewSize(width: width, height: nil)
            return renderer.nsImage
        }
        let wideCard = cardImage(projection, width: 800)
        let narrowCard = cardImage(projection, width: 280)
        if let path = ProcessInfo.processInfo.environment["TEXO_NOTIFICATION_CARD_SHOT"],
           let image = wideCard, let tiff = image.tiffRepresentation,
           let bitmap = NSBitmapImageRep(data: tiff),
           let png = bitmap.representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: path))
        }
        let shortNotification = AgentTaskNotification(event: ["status": "completed", "summary": "输出视频已生成。"])!
        let shortCard = cardImage(.init(value: shortNotification), width: 800)
        check("通知保持自身宽度上限", wideCard?.size.width == AgentTaskNotificationView.maximumWidth)
        check("多行内容使通知高度自动增长", (wideCard?.size.height ?? 0) > (shortCard?.size.height ?? 0))
        check("窄面板宽度收缩，全文继续换行", narrowCard?.size.width == 280 && (narrowCard?.size.height ?? 0) > (wideCard?.size.height ?? 0))
        check("辅助功能保留完整正文", projection.accessibilityLabel == projection.title + "，" + summary)
        check("两种渲染器读取同一 ViewModel 展示投影", model.notificationPresentations(for: model.displayRows)[5] == projection)
        check("普通通知仍保持原有样式", AgentTaskNotification(legacyNotice: "普通通知") == nil)
        feed(model, ["type":"turn_completed", "seq":8])
        check("正常轮次结束仍生效", !model.busy)
        let restored = AgentStreamModel(probeSessionID: "claude-task-notification-cache")
        defer { restored.detach() }
        try! restored.restorePanelForProbe(model.cachedPanelForProbe())
        check("缓存恢复保持消息与通知", restored.messages == model.messages)
        check("缓存恢复后完整正文直接可用", card(restored, 5)?.summary == summary && card(restored, 7)?.summary.contains("校验结果") == true)
        var cache = try! JSONSerialization.jsonObject(with: model.cachedPanelForProbe()) as! [String: Any]
        var cachedMessages = cache["messages"] as! [[String: Any]]
        cachedMessages[2]["role"] = cachedMessages[0]["role"]
        cachedMessages[2]["text"] = raw
        cache["messages"] = cachedMessages
        try! restored.restorePanelForProbe(JSONSerialization.data(withJSONObject: cache))
        check("旧 XML 缓存保留行 ID 并直接展示全文", restored.messages[2].id == 5 && card(restored, 5)?.summary == summary)
        let rendered = snapshot(model, defaultPath: "/tmp/texo-claude-task-notification.png")
        feed(model, ["type":"user_message", "seq":9, "text":"解释这个标签：<task-notification>"])
        check("提到标签的真实用户消息保留", model.messages.last?.role == .user)
        feed(model, ["type":"user_message", "seq":10, "tmux_source":"transcript:attachment", "text":raw, "files":[["id":"file", "name":"example.xml", "mime":"text/xml"]]])
        check("带附件的用户消息保留", model.messages.last?.role == .user && model.messages.last?.files?.count == 1)
        feed(restored, ["type":"session_started", "seq":20, "agent":"codex"])
        feed(restored, ["type":"user_message", "seq":21, "tmux_source":"transcript:other", "text":raw])
        check("其他 Agent 不改写用户消息", restored.messages.last?.role == .user)
        return rendered && passed
    }

    @MainActor
    private static func claudeTmuxCheck(path: String) -> Bool {
        guard let raw = try? String(contentsOfFile: path, encoding: .utf8) else { return false }
        let model = AgentStreamModel(probeSessionID: "claude-tmux")
        var sawQuestion = false
        var sawApproval = false
        var sawCompleted = false
        for line in raw.split(separator: "\n") {
            model.ingestForProbe(String(line))
            if let question = model.pendingUserInput {
                sawQuestion = sawQuestion || question.questions.contains { $0.multiSelect && $0.question == "选择哪些？" }
            }
            sawApproval = sawApproval || model.pendingApproval?.name == "Bash"
            if line.contains("\"type\": \"turn_completed\"") { sawCompleted = !model.busy }
        }
        if let expected = ProcessInfo.processInfo.environment["TEXO_TERMINAL_CARD"] {
            guard let input = model.pendingUserInput, let terminal = input.terminalCard,
                  terminal.kind == expected,
                  let data = try? JSONEncoder().encode(input),
                  let restored = try? JSONDecoder().decode(AgentStreamUserInput.self, from: data),
                  restored.terminalCard == terminal,
                  !model.messages.contains(where: { $0.role == .tool }) else {
                print("FAIL terminal card event/cache round trip")
                return false
            }
            if expected == "theme" {
                guard terminal.options.count == 7, terminal.selected == "theme:dark",
                      !input.questions.map(\.question).joined().contains("█████") else { return false }
            }
            // A previously running bridge has no new metadata. Preserve its
            // original whitespace and direct key controls after app upgrade.
            let legacy = AgentStreamUserInput(id: "terminal-old", callID: "", questions: [
                .init(id: "Claude 需要终端交互", header: "Claude 终端",
                      question: "Claude 需要终端交互\n\n  old terminal\n    aligned\n\n选择按键，或在其他回答中输入文字后发送。",
                      options: [], multiSelect: false)
            ])
            guard legacy.terminalCard?.screen == "  old terminal\n    aligned" else { return false }
            print("PASS terminal card event/cache round trip and legacy host fallback")
            return snapshot(model, defaultPath: "/tmp/texo-claude-setup.png")
        }
        let text = model.messages.map(\.text).joined(separator: "\n")
        let passed = sawQuestion && sawApproval && sawCompleted
            && model.supportsUserInput && model.supportsModelSelect
            && text.contains("已接入现有聊天界面") && !text.contains("SUBAGENT HIDDEN")
        print("\(passed ? "PASS" : "FAIL") actual Claude tmux events → native chat, question, approval, completion")
        return snapshot(model, defaultPath: "/tmp/texo-claude-tmux-pane.png") && passed
    }

    @MainActor
    private static func snapshot(_ model: AgentStreamModel, defaultPath: String) -> Bool {
        let width = Double(ProcessInfo.processInfo.environment["TEXO_SHOT_WIDTH"] ?? "") ?? 860
        let height = Double(ProcessInfo.processInfo.environment["TEXO_SHOT_HEIGHT"] ?? "")
            ?? (ProcessInfo.processInfo.environment["TEXO_COMPOSER_SHOT"] != nil ? 180.0 : 1120.0)
        let view = AgentStreamView(model: model)
            .frame(width: width, height: height)
            .preferredColorScheme(.dark)
        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(x: 0, y: 0, width: width, height: height)
        let window = ProbeSupport.OffscreenWindow(
            contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        defer { window.orderOut(nil) }
        window.contentView = hosting
        window.orderFront(nil)
        hosting.layoutSubtreeIfNeeded()
        ProbeSupport.settle(0.8)
        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
            print("✗ 画不出来")
            return false
        }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else {
            print("✗ 编不出 PNG")
            return false
        }
        if ProcessInfo.processInfo.environment["TEXO_PANE_DEBUG"] != nil {
            func dump(_ v: NSView, _ depth: Int) {
                if depth <= 3 {
                    print("  " + String(repeating: "  ", count: depth)
                        + "\(type(of: v)) y=\(Int(v.frame.minY)) h=\(Int(v.frame.height))")
                }
                v.subviews.forEach { dump($0, depth + 1) }
            }
            dump(hosting, 0)
        }
        let path = ProcessInfo.processInfo.environment["TEXO_SHOT"] ?? defaultPath
        try? data.write(to: URL(fileURLWithPath: path))
        print("✓ 对话面板画在 \(path)（\(rep.pixelsWide)×\(rep.pixelsHigh)）")
        return true
    }
}

private struct TranscriptTextViewProbeHost: View {
    @ObservedObject var model: AgentStreamModel
    @State private var expanded = TranscriptTextView.Expanded()
    var body: some View {
        TranscriptTextView(model: model, revision: model.revision, expanded: expanded) { toggle in
            switch toggle {
            case .group(let id): expanded.groups[id] = !(expanded.groups[id] ?? false)
            case .tool(let id): expanded.tools[id] = !(expanded.tools[id] ?? false)
            case .reasoning(let id): expanded.reasoning[id] = !(expanded.reasoning[id] ?? false)
            case .plan(let id): model.togglePlan(id); expanded.plans = model.expandedPlans
            case .subtasks(let id): model.toggleSubtasks(id); expanded.subtasks = model.expandedSubtasks
            case .subtask(let id, let task): model.toggleSubtask(id, task: task); expanded.subtaskDetails = model.expandedSubtaskDetails
            case .subtaskInstructions(let id, let task): model.toggleSubtask(id, task: task, instructions: true); expanded.subtaskInstructions = model.expandedSubtaskInstructions
            case .image, .link: break
            }
        }
    }
}


extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}


@MainActor final class Box<T> {
    var value: T
    init(_ value: T) { self.value = value }
}

@MainActor
final class RepaintCounter {
    var count = 0
    func reset() { count = 0 }
    func bump() { count += 1 }
}

struct CountingSidebar: View {
    @ObservedObject var model: WorkspaceModel
    let counter: RepaintCounter
    var body: some View {
        let _ = model.sessions.count
        counter.bump()
        return SidebarView(model: model)
    }
}
