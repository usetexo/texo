import AppKit
import Combine
import TexoCore
import SwiftUI

enum FeedbackProbe {
    private struct HitTarget: NSViewRepresentable {
        let button: NSButton
        func makeNSView(context: NSViewRepresentableContext<Self>) -> NSButton { button }
        func updateNSView(_ view: NSButton, context: NSViewRepresentableContext<Self>) {}
    }
    @MainActor
    static func run() -> Bool {
        let home = ProbeSupport.claimProbeRoot("feedback")
        defer { ProbeSupport.releaseProbeRoot(home) }
        let model = WorkspaceModel()
        defer { model.stop() }
        model.ignoreSyncedWorkspaceLayoutForProbe = true
        model.workspaces = Workspaces(list: [Workspace(id: "a", name: "A"), Workspace(id: "b", name: "B")])
        let a = WindowState(workspaceID: "a"), b = WindowState(workspaceID: "b")
        model.register(a); model.register(b); model.activate(b)
        model.select(nil, in: b)
        let first = FeedbackViewModel(model: model, window: a)
        let second = FeedbackViewModel(model: model, window: b)
        let row = FeedbackViewModel(model: model, window: a, session: "one")
        let otherRow = FeedbackViewModel(model: model, window: a, session: "two")
        let sidebar = SidebarListViewModel(model: model, window: a)
        let root = WorkspaceRootCoordinator(model: model, window: a)
        ProbeSupport.settle(0.05)
        var rootUpdates = 0, listUpdates = 0, sourceUpdates = 0, recovered = 0
        let subscriptions = [root.objectWillChange.sink { rootUpdates += 1 },
            sidebar.objectWillChange.sink { listUpdates += 1 },
            model.objectWillChange.sink { sourceUpdates += 1 }]
        defer { subscriptions.forEach { $0.cancel() } }
        var ok = true
        func check(_ passed: Bool, _ message: String) { print("\(passed ? "✓" : "✗") \(message)"); ok = passed && ok }
        let scope = FeedbackScope(workspace: "a", window: a.id, session: "one")
        func report() {
            model.feedback.report(source: "delete:one", scope: scope, title: "尚未确认删除结果",
                message: "tab 已恢复原位，请检查来源机器状态。", diagnostics: "socket closed; token=secret-value",
                recoveryTitle: "重新操作…") { recovered += 1 }
        }
        report(); ProbeSupport.settle(0.05)
        check(first.items.count == 1 && second.items.isEmpty, "A 窗口操作失败不出现在 B 窗口")
        model.applyAgentHistoryFailure(source: "agent-history:s9", session: "s9",
                                        message: "会话日志的序号倒退，不能安全续传")
        ProbeSupport.settle(0.05)
        let historyRow = FeedbackViewModel(model: model, window: b, session: "s9")
        let healthyRow = FeedbackViewModel(model: model, window: b, session: "s10")
        let landed = model.feedback.items.first { $0.source == "agent-history:s9" }
        check(landed?.scope.session == "s9" && historyRow.items.count == 1 && healthyRow.items.isEmpty,
              "历史续传失败只落在出问题的那个 tab 上")
        model.applyAgentHistoryFailure(source: "agent-history:s9", session: "s9", message: nil)
        ProbeSupport.settle(0.05)
        check(historyRow.items.isEmpty, "历史恢复了行上自己散掉")
        check(row.items.count == 1 && otherRow.items.isEmpty, "失败标记只归属对应 tab")
        check(model.activeWindow === b && b.selection == nil, "错误不切换窗口或选择")
        check(recovered == 0, "错误出现不自动重试请求")
        let id = first.items.first!.id
        for _ in 0..<30 { report() }
        ProbeSupport.settle(0.05)
        check(first.items.count == 1 && first.items.first?.id == id, "重复错误保持同一条记录")
        check(first.items.first?.occurrences == 31, "重复次数进入详情")
        check(rootUpdates == 0 && listUpdates == 0 && sourceUpdates == 0,
              "错误更新不发布业务模型、不重建会话列表和内容面板")
        check(first.items.first?.diagnostics.contains("secret-value") == false, "诊断内容入库前隐藏凭据")
        model.feedback.report(source: "rename:two", scope: .init(workspace: "a", session: "two"),
            title: "改名未完成", message: "新名称已保留", diagnostics: "rename failed")
        ProbeSupport.settle(0.05)
        check(first.items.count == 2 && row.items.count == 1 && otherRow.items.count == 1,
              "多个操作失败共存，不覆盖旧问题")
        model.feedback.report(source: "broker", scope: .init(), title: "本机连接已断开",
            message: "正在后台重连", diagnostics: "offline")
        ProbeSupport.settle(0.05)
        check(first.items.count == 3 && second.items.count == 1, "应用级连接状态对所有受影响窗口可见")
        model.feedback.resolve(source: "broker"); ProbeSupport.settle(0.05)
        check(first.items.count == 2 && second.items.isEmpty, "连接恢复只清连接状态，不清其他失败")
        model.feedback.recover(id)
        check(recovered == 1, "恢复动作只在用户明确调用时执行")
        check(first.items.contains { $0.id == id }, "开始重试不等于问题解决")
        model.feedback.resolve(source: "delete:one", scope: .init(workspace: "b"))
        check(model.feedback.items.contains { $0.id == id }, "其他工作区不能清掉同源错误")
        model.feedback.resolve(source: "delete:one", scope: scope); ProbeSupport.settle(0.05)
        check(first.items.count == 1 && row.items.isEmpty, "确认成功后只移除对应错误")
        model.feedback.recover(id)
        check(recovered == 1, "已解决问题不能重放过时恢复动作")

        let credentials = "Authorization: Bearer abcdef\npassword=pwd\nhttps://user:pass@example.test/?api_key=xyz"
        let clean = FeedbackText.diagnostics(credentials)
        check(FeedbackText.isCancellation(CancellationError())
              && FeedbackText.isCancellation(URLError(.cancelled))
              && !FeedbackText.isCancellation(URLError(.timedOut)), "取消静默退出，超时仍作为真实失败处理")
        check(!["abcdef", "pwd", "user:pass", "xyz"].contains { clean.contains($0) }, "详情和复制使用同一份脱敏诊断")
        check(FeedbackText.diagnostics(String(repeating: "x", count: 30_000)).count <= 16_384,
              "长诊断有界，不放大状态入口")
        check(FeedbackText.summary("socket writeFailed(errno: 32)") == L10n.tr("Operation incomplete. See details."),
              "原始技术错误不直接成为用户文案")
        check(FeedbackText.summary("改名失败：socket path /tmp/a") == "改名失败", "简短结果与原始诊断分开")
        let before = NSHostingView(rootView: LocalFeedbackButton(title: "未能保存图片", error: nil)).fittingSize
        let after = NSHostingView(rootView: LocalFeedbackButton(title: "未能保存图片", error: String(repeating: "长错误", count: 200))).fittingSize
        check(before == after && after.width <= 30 && after.height <= 30, "错误前后状态槽尺寸不变，不挤动内容")

        a.workspaceID = "b"; ProbeSupport.settle(0.05)
        check(first.items.isEmpty, "切换工作区不把旧错误带到新内容")
        a.workspaceID = "a"; ProbeSupport.settle(0.05)
        check(first.items.count == 1, "回到来源工作区仍能找到未解决问题")
        let button = NSButton(title: "关闭", target: nil, action: nil)
        let hitWindow = ProbeSupport.OffscreenWindow(contentRect: NSRect(x: -10000, y: -10000, width: 40, height: 40),
            styleMask: [.borderless], backing: .buffered, defer: false)
        let hitHost = NSHostingView(rootView: HitTarget(button: button).frame(width: 40, height: 40)
            .overlay { WorkspaceFeedbackButton(model: model, window: a, session: "hit-test") })
        let slot = NSHostingView(rootView: WorkspaceFeedbackButton(model: model, window: a, session: "hit-test"))
        let emptySlotSize = slot.fittingSize
        hitWindow.contentView = hitHost; hitWindow.orderBack(nil)
        ProbeSupport.settle(0.1); hitHost.layoutSubtreeIfNeeded()
        let point = NSPoint(x: 20, y: 20)
        check(hitHost.hitTest(point) === button, "没有错误时状态覆盖层不挡住原关闭按钮")
        model.feedback.report(source: "hit-test", scope: .init(workspace: "a", session: "hit-test"),
            title: "需要处理", message: "检查状态", diagnostics: "fixture")
        ProbeSupport.settle(0.1); hitHost.layoutSubtreeIfNeeded()
        check(hitHost.hitTest(point) !== button, "出现错误时可点击状态入口，不误触原关闭按钮")
        check(slot.fittingSize == emptySlotSize && emptySlotSize == NSSize(width: DesignTokens.minimumTarget, height: DesignTokens.minimumTarget),
              "空占位与错误入口保持相同的固定尺寸")
        model.feedback.resolve(source: "hit-test")
        ProbeSupport.settle(0.05)
        hitHost.layoutSubtreeIfNeeded()
        check(hitHost.hitTest(point) === button, "问题解决后占位恢复透传点击")
        hitWindow.orderOut(nil); hitWindow.contentView = nil
        check(archiveButtonSurvivesFeedback(model: model, window: a),
              "窄侧栏出现错误后，感叹号可见且归档按钮的整块区域保持原样")
        if let path = ProcessInfo.processInfo.environment["TEXO_SHOT"] {
            let native = ProbeSupport.OffscreenWindow(contentRect: NSRect(x: -10000, y: -10000, width: 320, height: 240),
                styleMask: [.borderless], backing: .buffered, defer: false)
            let host = NSHostingView(rootView: FeedbackDetails(title: "尚未确认删除结果",
                message: "tab 已恢复原位。请检查来源机器状态，再决定是否重新操作。",
                diagnostics: "fixture", occurrences: 31, recoveryTitle: "重新操作…", recover: {})
                .padding(16).frame(width: 320, height: 240).background(AppTheme.sidebar).preferredColorScheme(.dark))
            native.contentView = host; native.orderBack(nil)
            ProbeSupport.settle(0.1); host.layoutSubtreeIfNeeded()
            if let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: bitmap)
                if let png = bitmap.representation(using: .png, properties: [:]) { try? png.write(to: URL(fileURLWithPath: path)) }
            }
            native.orderOut(nil); native.contentView = nil
        }
        let expected = first.items.first?.id
        ProbeSupport.settle(10.2)
        check(first.items.first?.id == expected, "未解决错误超过旧倒计时仍然保留")
        return ok
    }

    @MainActor
    private static func archiveButtonSurvivesFeedback(model: WorkspaceModel, window: WindowState) -> Bool {
        let id = "sidebar-archive-feedback"
        guard let session = ProbeSupport.fakeSession(id: id, socket: "/tmp/feedback.sock", pid: 1,
            kind: .agentStream(), title: "测试窄侧栏上的长会话标题") else { return false }
        let width: CGFloat = 210
        let host = NSHostingView(rootView: SessionRow(
            bits: .empty, session: session, machineLabel: "remote", model: model, favicons: model.favicons,
            changeCount: 0, pendingCount: 0, expanded: false, showsClose: true,
            toggleExpanded: {}, badgeBackdrop: AppTheme.sidebar
        ).environment(\.windowState, window)
            .frame(width: width).background(AppTheme.sidebar))
        let native = ProbeSupport.OffscreenWindow(contentRect: NSRect(x: -10000, y: -10000,
            width: width, height: RowView.rowHeight), styleMask: [.borderless], backing: .buffered, defer: false)
        native.contentView = host; native.orderBack(nil)
        defer { native.orderOut(nil); native.contentView = nil }
        ProbeSupport.settle(0.1); host.layoutSubtreeIfNeeded()
        guard let before = Bitmap(view: host) else { return false }
        let scope = FeedbackScope(workspace: window.workspaceID, window: window.id, session: id)
        model.feedback.report(source: id, scope: scope, title: "归档未完成", message: "检查状态", diagnostics: "fixture")
        defer { model.feedback.resolve(source: id, scope: scope) }
        ProbeSupport.settle(0.1); host.layoutSubtreeIfNeeded()
        guard let after = Bitmap(view: host), before.width == after.width, before.height == after.height else {
            return false
        }
        let archiveStart = after.width - Int(RowView.trailingSlot * after.scale)
        func differs(in columns: Range<Int>) -> Bool {
            (0..<after.height).contains { y in
                columns.contains { x in before.pixel(x: x, y: y) != after.pixel(x: x, y: y) }
            }
        }
        return differs(in: 0..<archiveStart) && !differs(in: archiveStart..<after.width)
    }
}
