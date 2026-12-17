import AppKit
import TexoCore
import Testing
@testable import TexoApp

@Suite(.serialized) @MainActor
struct ComposerPolishTests {
    @Test func permissionChipAndMenuLocalizeOnlyTexoModes() throws {
        for agent in ["texo-agent", "opencode"] {
            let model = AgentStreamModel(probeSessionID: "permission-label", agentTool: agent)
            defer { model.detach() }
            model.ingestForProbe(#"{"type":"permission_modes","seq":1,"modes":[{"id":"auto","name":"自动","description":"权限规则与模型分类器自动审核；不确定时请你确认"}]}"#)
            model.ingestForProbe(#"{"type":"permission_mode_selected","seq":2,"mode":"auto"}"#)
            let expected = agent == "texo-agent" ? L10n.tr("Auto") : "自动"
            #expect(model.modeSelectionLabel == expected)
            let menu = AgentNativeMenus.permissionMenu(for: model)
            let item = try #require(menu.items.first { $0.state == .on })
            #expect(item.title == expected)
            let detail = agent == "texo-agent"
                ? L10n.tr("Use rules and a model to review actions automatically. Ask for confirmation when unsure.")
                : "权限规则与模型分类器自动审核；不确定时请你确认"
            #expect(item.subtitle == detail)
            #expect(model.permissionModes.first?.name == "自动")
            #expect(model.selectedPermissionMode == "auto")
        }
    }

    @Test func failedWriteAndTabSwitchPreserveBothDrafts() {
        let composer = AgentComposerViewModel(store: AgentTextDraftStore())
        composer.bindDraft(to: "local/first")
        composer.draft = "  未发送\n"
        #expect(!composer.submit(using: { _ in false }))
        composer.bindDraft(to: "local/second")
        composer.draft = "第二条"
        composer.bindDraft(to: "local/first")
        #expect(composer.draft == "  未发送\n")
        composer.append("模板")
        #expect(composer.draft == "  未发送\n\n模板")
        composer.bindDraft(to: "local/second")
        #expect(composer.draft == "第二条")
    }

    @Test func uncertainWriteRecoversOnlyItsOriginalEmptyVersion() throws {
        let composer = AgentComposerViewModel(store: AgentTextDraftStore())
        composer.bindDraft(to: "local/first")
        for edited in [false, true] {
            composer.draft = "原文  "
            let original = try #require(composer.draftSnapshot)
            #expect(composer.submit(using: { _ in true }))
            composer.rememberSubmission(original) { true }
            if edited { composer.draft = "新草稿" }
            composer.bindDraft(to: "local/second")
            composer.draft = "另一个会话"
            composer.presentConnectionError("送达待确认")
            #expect(composer.draft == "另一个会话")
            composer.bindDraft(to: "local/first")
            #expect(composer.draft == (edited ? "新草稿" : "原文  "))
        }
    }

    @Test func clearTouchedRevalidatesTheSessionAfterConfirmation() throws {
        let model = WorkspaceModel()
        var session = try #require(ProbeSupport.fakeSession(id: "cr1-clear", socket: "/tmp/cr1-clear.sock",
                                                           pid: 1, createdAt: 1, agent: ("claude", "/tmp")))
        session.touched = ["a", "b"]
        model.inventoryForProbe([session])
        model.toggleExpanded(sessionID: session.id)
        let menu = NativeSessionMenuBuilder.makeMenu(session: session, model: model, window: model.activeWindow)
        #expect(menu.item(withTitle: "Clear change history (2)") != nil)
        model.requestClearTouched(session) { _ in false }
        #expect(model.expandedSessions.contains(session.id))

        var updated = session
        updated.touched.append("c")
        model.requestClearTouched(session) { presented in
            #expect(presented.touched == ["a", "b"])
            model.inventoryForProbe([updated])
            return true
        }
        #expect(model.expandedSessions.contains(session.id))
        model.requestClearTouched(session) { _ in
            model.inventoryForProbe([])
            return true
        }
        #expect(model.expandedSessions.contains(session.id))
        model.inventoryForProbe([updated])
        model.requestClearTouched(session) { $0.touched == ["a", "b", "c"] }
        #expect(!model.expandedSessions.contains(session.id))
    }

    @Test func compactTextButtonsIncludeHitAreaAroundTheCaption() {
        for title in ["清除", "复制诊断信息"] {
            let button = NativeCompactTextButton(title: title)
            button.sizeToFit()
            button.setFrameSize(button.intrinsicContentSize)
            #expect(button.bounds.width >= DesignTokens.minimumTarget)
            #expect(button.bounds.height >= DesignTokens.minimumTarget)
            #expect(button.hitTest(NSPoint(x: 1, y: 1)) === button)
            #expect(button.hitTest(NSPoint(x: button.bounds.maxX - 1, y: button.bounds.maxY - 1)) === button)
            var clicks = 0
            button.onPress = { clicks += 1 }
            button.performClick(nil)
            #expect(clicks == 1)
        }
    }

    @Test func destructiveConfirmationGoesThroughConfirmSheet() {
        var asked: [String] = []
        ConfirmSheet.answerForProbe = { asked.append($0); return false }
        defer { ConfirmSheet.answerForProbe = nil }
        #expect(!EditConfirmation.ask("停止当前任务？", detail: "草稿会保留。", action: "停止"))
        #expect(asked == ["停止当前任务？"])
        ConfirmSheet.answerForProbe = { _ in true }
        #expect(EditConfirmation.ask("清除？", detail: "", action: "清除"))
    }

    @Test func nativeEntryAndSearchInteraction() throws {
        let button = NativeInboxButton(frame: NSRect(x: 0, y: 0, width: 220, height: 34))
        var tapped = 0
        button.open = { tapped += 1 }
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            button.appearance = NSAppearance(named: name)
            var counts = InboxCounts()
            counts.total = 100
            button.configure(counts: counts, elsewhere: 2, centered: false, floating: false)
            #expect(button.titleOffset >= DesignTokens.Space.small + button.badgeWidth + 2)
            #expect(button.intrinsicContentSize.height >= DesignTokens.minimumTarget)
            let bitmap = try #require(button.bitmapImageRepForCachingDisplay(in: button.bounds))
            button.cacheDisplay(in: button.bounds, to: bitmap)
            button.performClick(nil)
        }
        #expect(tapped == 2)
        let search = NativeSidebarSearch(frame: button.frame)
        let field = try #require(search.subviews.first as? NSSearchField)
        var closed = false
        search.close = { closed = true }
        search.configure(text: "abc", focus: false, request: 1)
        #expect(search.control(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        #expect(closed && field.stringValue.isEmpty)
    }
}
