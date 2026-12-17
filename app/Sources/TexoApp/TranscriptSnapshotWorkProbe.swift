import Foundation

/// Exercises the snapshot rebuild and equality work that also runs when a
/// gesture releases buffered output. No window, user history, or model calls.
enum TranscriptSnapshotWorkProbe {
    @MainActor static func run() -> Bool {
        let model = AgentStreamModel(probeSessionID: "snapshot-work")
        defer { model.detach() }
        var sequence = 0
        func feed(_ value: [String: Any]) {
            sequence += 1
            var value = value
            value["seq"] = sequence
            model.ingestForProbe(String(decoding: try! JSONSerialization.data(withJSONObject: value), as: UTF8.self))
        }
        var ok = true
        func check(_ label: String, _ value: Bool) {
            print("\(value ? "PASS" : "FAIL") \(label)")
            ok = value && ok
        }
        let domain = AgentTranscriptModel()
        domain.insert(.init(id: 20, role: .user, text: "本机消息"))
        domain.insert(.init(id: 10, role: .assistant, text: "更早的消息"))
        check("standalone Model orders canonical messages without a ViewModel", domain.messages.map(\.id) == [10, 20])
        domain.requestTool(["call_id": "call", "name": "shell", "summary": "pwd"], sequence: 30, sessionBoundary: 0)
        domain.updateTool(["call_id": "call"], fallbackID: 40, sessionBoundary: 0) {
            $0.phase = .done(success: true); $0.output = "原始输出。"
        }
        domain.requestTool(["call_id": "call", "name": "shell", "summary": "较早请求的摘要"], sequence: 30, sessionBoundary: 0)
        let completedRevision = domain.revision
        domain.updateTool(["call_id": "call"], fallbackID: 35, sessionBoundary: 0) { $0.phase = .running }
        check("Model rejects stale tool phases and preserves completed output", domain.revision == completedRevision
              && domain.messages.last?.tool?.phase == .done(success: true)
              && domain.messages.last?.tool?.output == "原始输出。")
        domain.requestTool(["call_id": "active", "name": "read"], sequence: 60, sessionBoundary: 0)
        domain.resetToolActivity(before: 70)
        check("Model interrupts previous runtime activity without changing completed tools",
              domain.messages.last?.tool?.phase == .interrupted && domain.messages[2].tool?.phase == .done(success: true))
        let older = AgentTranscriptModel()
        older.insert(.init(id: 5, role: .assistant, text: "旧历史"))
        older.registerAssistant("old", message: 5)
        older.insert(.init(id: 20, role: .user, text: "不能覆盖当前消息"))
        older.insert(.init(id: 80, role: .assistant, text: "范围之外"))
        domain.mergeHistory(from: older, before: 50)
        check("Model history merge preserves current identities and bounded older ranges",
              domain.messages.map(\.id) == [5, 10, 20, 30, 60]
              && domain.messages[2].text == "本机消息" && domain.assistantItems["old"] == 5)
        let output = String(repeating: "工具输出保留中文、空白和组合字符 e\u{301}。\n", count: 16)
        let calls = 700
        feed(["type": "session_started", "agent": "codex", "cwd": "/tmp", "capabilities": ["prompt"]])
        var firstTool: UInt64 = 0
        for group in 0..<10 {
            feed(["type": "user_message", "text": "历史任务 \(group)"])
            for index in 0..<70 {
                let call = "work-\(group)-\(index)"
                if firstTool == 0 { firstTool = UInt64(sequence + 1) }
                feed(["type": "tool_requested", "call_id": call, "name": "shell", "summary": "检查 \(index)"])
                feed(["type": "tool_completed", "call_id": call, "success": true, "output": output + "\(group)/\(index)"])
            }
            feed(["type": "assistant_message", "item": "done-\(group)", "text": "已完成。"])
        }
        feed(["type": "assistant_message", "item": "live", "text": "继续输出。"])
        func groups() -> [TranscriptRowSnapshot] {
            model.snapshots.filter { if case .tools = $0.kind { return true }; return false }
        }
        let original = groups()
        check("tool-heavy fixture has ten collapsed activity groups", original.count == 10 && original.allSatisfy {
            if case .tools(let group) = $0.kind { return !group.expanded && group.entries.count == 70 }; return false
        })
        var durations: [Double] = []
        var unchanged = true
        let initialRowProjections = model.rowProjectionCount
        for _ in 0..<100 {
            let start = ProcessInfo.processInfo.systemUptime
            feed(["type": "assistant_delta", "item": "live", "text": "增量。"])
            unchanged = (groups() == original) && unchanged
            durations.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
        }
        check("unrelated assistant output preserves every historical tool snapshot", unchanged)
        check("unrelated output only reprojects the changing assistant row", model.rowProjectionCount - initialRowProjections == 100)
        let sorted = durations.sorted()
        print("METRIC snapshot-work " + String(decoding: try! JSONSerialization.data(withJSONObject: [
            "calls": calls, "outputBytes": output.utf8.count * calls, "updates": durations.count,
            "p50MS": sorted[sorted.count / 2], "p95MS": sorted[Int(Double(sorted.count - 1) * 0.95)],
            "maxMS": sorted.last!, "totalMS": durations.reduce(0, +)
        ], options: [.sortedKeys]), as: UTF8.self))
        let derived = model.presentationDerivationCount
        for _ in 0..<1000 { _ = model.snapshots; _ = model.transcriptEntries; _ = model.displayRows }
        check("binding reads never derive or mutate the transcript", model.presentationDerivationCount == derived)
        model.toggleGroup(firstTool)
        model.toggleTool(firstTool)
        guard let row = groups().first, case .tools(let group) = row.kind,
              case .call(let call) = group.entries.first else { check("tool details remain available", false); return false }
        check("explicit expansion still changes the snapshot", group.expanded && call.expanded && groups() != original)
        check("expanded detail preserves the exact summary and output", call.detail == "检查 0\n\n" + output + "0/0")
        model.setScrollInteraction(active: true)
        let held = model.snapshots
        feed(["type": "assistant_delta", "item": "live", "text": "手势期间缓冲。"])
        check("tool-heavy history stays fixed during a gesture", model.snapshots == held)
        model.setScrollInteraction(active: false)
        check("gesture release commits all buffered output", ProbeSupport.waitFor(timeout: 1) { model.snapshots != held })
        feed(["type": "tool_completed", "call_id": "work-0-0", "success": false, "output": "新的失败输出。"])
        guard let updated = groups().first, case .tools(let changed) = updated.kind,
              case .call(let changedCall) = changed.entries.first else { return false }
        check("changed tool output invalidates equality and keeps details current", updated != row
              && changedCall.detail == "检查 0\n\n新的失败输出。" && changed.failed == 1)
        model.paneGate.setVisible(false)
        let hidden = model.snapshots
        let businessText = model.messages.last?.text
        feed(["type": "assistant_delta", "item": "live", "text": "后台新内容。"])
        check("hidden Model data advances while ViewModel document bindings stay fixed",
              model.messages.last?.text != businessText && model.snapshots == hidden)
        model.paneGate.setVisible(true)
        check("showing the pane commits the latest Model contents", model.snapshots != hidden)
        let longSummary = "开始 👨‍👩‍👧‍👦 " + String(repeating: "保留 e\u{301} 和工具参数。", count: 1500) + " 命令结尾\n第二行详情"
        feed(["type": "tool_requested", "call_id": "long-preview", "name": "shell", "summary": longSummary])
        guard let last = groups().last, case .tools(let longGroup) = last.kind,
              case .call(let longCall) = longGroup.entries.last else { return false }
        check("long tool labels are bounded before entering native text layout",
              longCall.summaryPreview.count == 240 && (longGroup.current?.count ?? 0) < 260)
        check("tool previews preserve both ends and Unicode graphemes",
              longCall.summaryPreview.hasPrefix("开始 👨‍👩‍👧‍👦 ") && longCall.summaryPreview.hasSuffix("命令结尾")
              && !longCall.summaryPreview.contains("第二行"))
        check("bounded labels keep the full original tool details", longCall.summary == longSummary && longCall.detail == longSummary)
        check("short and empty tool summaries retain their labels",
              TranscriptTextPreview.line("pwd\n详细说明") == "pwd" && TranscriptTextPreview.line("pwd\r\n详细说明") == "pwd"
              && TranscriptTextPreview.line("") == "")
        let previews = model.toolPreviewProjectionCount
        feed(["type": "tool_started", "call_id": "long-preview"])
        feed(["type": "tool_completed", "call_id": "long-preview", "success": true, "output": "新输出"])
        check("tool phase and output changes reuse unchanged summary previews", model.toolPreviewProjectionCount == previews)
        return ok
    }
}
