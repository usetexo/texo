import AppKit
import TexoCore
import Network
import SwiftUI

/// Real loopback pages and the production floating panel; no real accounts or tabs.
enum FloatingBrowserProbe {
    @MainActor
    static func run(chromium: Bool = false) -> Bool {
        var ok = true
        func check(_ passed: Bool, _ message: String) {
            print("\(passed ? "✓" : "✗") \(message)")
            ok = passed && ok
        }
        let previousApplication = NSWorkspace.shared.frontmostApplication
        defer { previousApplication?.activate(options: []); dispatchEvents(for: 0.1) }
        // This runs inside App.init, before the normal launch event. Finish that
        // transition before asserting native key-window and sheet ownership.
        NSApp.finishLaunching()
        NSApp.activate(ignoringOtherApps: true)
        let root = URL(fileURLWithPath: Paths.root()).appendingPathComponent("chromium")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if chromium {
            WebEngine.bootstrap(rootCache: root.path)
            check(WebEngine.current == .chromium, "真实 Chromium 启动")
            guard WebEngine.current == .chromium else { return false }
        }
        guard let server = FloatingBrowserProbeServer() else { return false }
        defer { server.stop() }
        guard ProbeSupport.waitFor({ server.port != 0 }) else { return false }
        let url = "http://127.0.0.1:\(server.port)/"
        var settings = AppSettings()
        settings.homePage = url
        let identity = WebProfile(id: UUID(), name: "测试身份")
        let otherIdentity = WebProfile(id: UUID(), name: "工作身份")
        settings.webProfiles = [identity, otherIdentity]
        let profile = identity.token
        let context = FloatingBrowserContext(profile: profile, profileName: "测试身份", settings: settings)
        let tool = FloatingBrowser()
        defer { tool.discard() }
        let first = Fixture(draft: "保留这段草稿")
        let second = Fixture(draft: "第二扇窗口草稿")
        defer { first.window.orderOut(nil); second.window.orderOut(nil) }
        first.window.makeKeyAndOrderFront(nil)
        first.window.makeFirstResponder(first.input)
        dispatchEvents(for: 0.1)
        NSApp.activate(ignoringOtherApps: true)
        dispatchEvents(for: 0.1)
        let mainFrame = first.input.frame
        var keyFlags: [Bool] = []
        tool.onFocusChanged = { keyFlags.append($0) }
        tool.show(in: first.owner, host: first.nativeHost, context: context)
        tool.window?.alphaValue = 0
        dispatchEvents(for: 0.1)
        guard let tab = tool.selectedTab, let panel = tool.window else { return false }
        let pane = tab.pane
        check(loaded(pane, at: url), "悬浮浏览器加载真实本地网页")
        guard loaded(pane, at: url), let pageView = pane.hostedView else { return false }
        check(pane.engine.usesChromiumAPI, "采用 Chromium 内核")
        check(panel.parent === first.window && pageView.window === panel, "网页位于独立悬浮窗")
        check(first.input.frame == mainFrame, "打开浏览器不改变主界面尺寸")
        check(panel.styleMask.contains(.resizable) && panel.isMovable, "窗口支持拖动与缩放")
        check(tool.isKey && keyFlags.last == true, "浏览器键盘归属同步给关闭菜单")
        check(pane.profile == profile, "首次打开采用当前普通浏览身份")
        _ = evaluate("document.getElementById('draft').value='页面中的草稿'; window.scrollTo(0,600); document.cookie='floating=ok;path=/'; localStorage.setItem('floating','kept'); window.token", pane)
        let token = evaluate("window.token", pane) as? String
        let scroll = (evaluate("window.scrollY", pane) as? NSNumber)?.doubleValue ?? 0
        check(token != nil && scroll > 0, "页面中建立真实草稿、滚动和运行状态")
        tool.hide()
        check(!panel.isVisible && tool.tabs.count == 1 && !pane.isDiscarded, "收起保留网页实例和标签")
        check(first.window.firstResponder === first.input && first.input.string == "保留这段草稿",
              "收起恢复原输入位置和草稿")
        let hiddenFrame = panel.frame
        tool.show(in: first.owner, host: first.nativeHost, context: context)
        dispatchEvents(for: 0.05)
        check(pane.hostedView === pageView && panel.frame == hiddenFrame, "重开保留同一网页和窗口位置尺寸")
        check(evaluate("window.token", pane) as? String == token, "收起重开没有重新加载页面")
        check(evaluate("document.getElementById('draft').value", pane) as? String == "页面中的草稿",
              "页面表单原样保留")
        check((evaluate("window.scrollY", pane) as? NSNumber)?.doubleValue == scroll, "滚动位置原样保留")
        check((evaluate("document.cookie", pane) as? String)?.contains("floating=ok") == true,
              "收起保留 Cookie 登录数据")
        check(evaluate("localStorage.getItem('floating')", pane) as? String == "kept", "本地存储保留")
        pane.load(url + "two")
        check(loaded(pane, at: url + "two") && pane.canGoBack, "地址导航建立前进后退历史")
        tool.hide(); tool.show(in: first.owner, host: first.nativeHost, context: context)
        pane.goBack()
        check(loaded(pane, at: url) && pane.canGoForward, "收起后仍能后退")
        pane.goForward()
        check(loaded(pane, at: url + "two"), "收起后仍能前进")
        let secondTab = tool.newTab(url: url)
        check(loaded(secondTab.pane, at: url), "新标签实际加载页面")
        check(secondTab.pane.profile == profile, "新标签沿用所选页的普通浏览身份")
        check((evaluate("document.cookie", secondTab.pane) as? String)?.contains("floating=ok") == true,
              "同一浏览器标签共享登录 Cookie")
        check(evaluate("localStorage.getItem('floating')", secondTab.pane) as? String == "kept",
              "同一浏览器标签共享本地存储")
        _ = evaluate("window.keptAcrossTabs='yes'; window.scrollTo(0,400)", secondTab.pane)
        tool.selectTab(tab.id); dispatchEvents(for: 0.05)
        check(pane.hostedView === pageView && pageView.window === panel, "切换标签复用原网页实例")
        tool.selectTab(secondTab.id); dispatchEvents(for: 0.05)
        check(evaluate("window.keptAcrossTabs", secondTab.pane) as? String == "yes",
              "切换标签不会刷新页面")
        check((evaluate("window.scrollY", secondTab.pane) as? NSNumber)?.intValue == 400,
              "切换标签保留页面滚动位置")
        let originalCount = tool.tabs.count
        secondTab.pane.onOpenNewWindow?(url + "popup")
        check(tool.tabs.count == originalCount + 1 && tool.pane?.profile == profile,
              "页面新窗口回调在此浏览器建立同身份标签")
        if let popup = tool.selectedTab {
            check(loaded(popup.pane, at: url + "popup"), "新窗口链接实际在新标签加载")
            tool.closeTab(popup.id)
        }
        tool.selectTab(secondTab.id)
        let focusBefore = tool.addressFocusRequest
        tool.focusAddress(); dispatchEvents(for: 0.1)
        check(tool.addressFocusRequest > focusBefore && panel.firstResponder is NSTextView,
              "定位地址栏把键盘交给可编辑输入框")
        let originalSize = panel.contentView?.bounds.size ?? panel.frame.size
        panel.setContentSize(NSSize(width: originalSize.width + 40, height: originalSize.height + 40))
        panel.contentView?.layoutSubtreeIfNeeded()
        check(first.input.frame == mainFrame, "缩放浏览器不改变主界面尺寸")
        panel.setFrameOrigin(NSPoint(x: panel.frame.minX, y: max(panel.frame.minY, NSScreen.main?.visibleFrame.minY ?? 0)))
        let normalFrame = panel.frame
        tool.toggleExpanded(); check(tool.isExpanded, "窗口可临时放大")
        tool.toggleExpanded(); check(!tool.isExpanded && panel.frame == normalFrame, "还原到原位置尺寸")
        first.owner.workspaceID = "另一个工作区"
        check(tool.isShown(in: first.owner) && tool.tabs.count == 2, "切换工作区保留浏览器标签")
        var otherContext = context
        otherContext.profile = UUID().uuidString
        tool.show(in: second.owner, host: second.nativeHost, context: otherContext); dispatchEvents(for: 0.05)
        check(panel.parent === second.window && tool.tabs.count == 2, "另一主窗接过同一浏览器")
        check(tool.pane === secondTab.pane && tool.pane?.profile == profile,
              "接到另一工作区不改变已有页面或登录身份")
        tool.hide()
        check(second.window.firstResponder === second.input && second.input.string == "第二扇窗口草稿",
              "收起回到第二主窗的原输入位置")
        tool.show(in: second.owner, host: second.nativeHost, context: otherContext)
        tool.closeHost(second.owner)
        NSApp.activate(ignoringOtherApps: true)
        dispatchEvents(for: 0.1)
        tool.show(in: first.owner, host: first.nativeHost, context: context)
        check(panel.parent === first.window && tool.tabs.count == 2, "关闭承载主窗后仍可接回所有页面")
        first.window.makeKeyAndOrderFront(nil); first.window.makeFirstResponder(first.input)
        dispatchEvents(for: 0.05)
        check(!tool.isKey && panel.isVisible && keyFlags.last == false, "浏览器开着时主界面仍可输入")
        tool.hide()
        check(first.window.firstResponder === first.input, "从主界面收起浏览器不会抢焦点")
        NSApp.activate(ignoringOtherApps: true)
        dispatchEvents(for: 0.1)
        tool.show(in: first.owner, host: first.nativeHost, context: context); dispatchEvents(for: 0.1)
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 160),
                             styleMask: [.titled], backing: .buffered, defer: false)
        panel.beginSheet(sheet)
        let sheetOwned = ProbeSupport.waitFor(timeout: 3) {
            dispatchEvents(for: 0.01)
            return sheet.isKeyWindow && tool.isKey && keyFlags.last == true
        }
        check(sheetOwned, "浏览器登录弹框仍归浏览器关闭命令管理")
        if !sheetOwned {
            print("  ! key=\(NSApp.keyWindow?.title ?? "nil") sheetKey=\(sheet.isKeyWindow) browserKey=\(tool.isKey) parent=\(sheet.sheetParent === panel)")
        }
        panel.endSheet(sheet); sheet.orderOut(nil); dispatchEvents(for: 0.05)
        func key(_ text: String, code: UInt16, flags: NSEvent.ModifierFlags) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: panel.windowNumber, context: nil, characters: text,
                charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!
        }
        let countBeforeKey = tool.tabs.count
        check(panel.performKeyEquivalent(with: key("t", code: 17, flags: .command))
                && tool.tabs.count == countBeforeKey + 1, "浏览器内 ⌘T 新建网页标签")
        check(panel.performKeyEquivalent(with: key("l", code: 37, flags: .command)), "浏览器内 ⌘L 进入地址栏")
        check(panel.performKeyEquivalent(with: key("w", code: 13, flags: .command))
                && tool.isVisible && tool.tabs.count == countBeforeKey,
              "⌘W 关当前网页标签，别的标签和窗口都还在")
        tool.show(in: first.owner, host: first.nativeHost, context: context)
        check(panel.performKeyEquivalent(with: key("~", code: FloatingToggleKeys.graveKeyCode, flags: [.control, .shift]))
                && !tool.isVisible, "⌃⇧` 可在浏览器里收起窗口")
        tool.show(in: first.owner, host: first.nativeHost, context: context)
        panel.performClose(nil)
        check(!tool.isVisible && tool.tabs.count == countBeforeKey, "系统关闭命令保留所有页面")
        tool.show(in: first.owner, host: first.nativeHost, context: context)
        for id in tool.tabs.map(\.id) { tool.closeTab(id) }
        check(tool.tabs.isEmpty && !tool.isVisible, "关闭最后一个标签才结束页面并收起窗口")
        tool.show(in: first.owner, host: first.nativeHost, context: context)
        check(tool.tabs.count == 1 && tool.pane !== pane, "关闭全部页面后可以重新打开")
        guard let identityTab = tool.selectedTab else { return false }
        let oldPane = identityTab.pane
        check(loaded(oldPane, at: url), "身份切换前加载原身份页面")
        let staleTitle = oldPane.onTitle
        let stalePopup = oldPane.onOpenNewWindow
        let staleEngine = oldPane.onEngineMismatch
        tool.setProfile(otherIdentity.token, for: identityTab.id)
        let workPane = identityTab.pane
        check(workPane !== oldPane && workPane.profile == otherIdentity.token
                && loaded(workPane, at: url), "仅重建当前标签，在同一地址使用另一身份")
        check((evaluate("document.cookie", workPane) as? String)?.contains("floating=ok") == false
                && evaluate("localStorage.getItem('floating')", workPane) is NSNull,
              "另一身份无法读取原身份的 Cookie 和本地存储")
        _ = evaluate("document.cookie='work=ok;path=/';localStorage.setItem('work','kept');window.kept='untouched'", workPane)
        let workToken = evaluate("window.token", workPane) as? String
        let accountTab = tool.newTab(url: url)
        check(accountTab.pane.profile == otherIdentity.token && loaded(accountTab.pane, at: url)
                && (evaluate("document.cookie", accountTab.pane) as? String)?.contains("work=ok") == true,
              "新标签继承来源标签身份并共享该身份的登录数据")
        tool.setProfile(profile, for: accountTab.id)
        let personalPane = accountTab.pane
        check(loaded(personalPane, at: url)
                && (evaluate("document.cookie", personalPane) as? String)?.contains("floating=ok") == true
                && evaluate("localStorage.getItem('floating')", personalPane) as? String == "kept",
              "切回原身份恢复其已有 Cookie 和本地存储")
        check((evaluate("document.cookie", personalPane) as? String)?.contains("work=ok") == false
                && evaluate("localStorage.getItem('work')", personalPane) is NSNull,
              "同一地址的两个标签保持各自身份隔离")
        check(identityTab.pane === workPane && evaluate("window.token", workPane) as? String == workToken
                && evaluate("window.kept", workPane) as? String == "untouched",
              "切换一个标签不会刷新或改动另一个标签")
        tool.setProfile(profile, for: accountTab.id)
        tool.setProfile(UUID().uuidString, for: accountTab.id)
        check(accountTab.pane === personalPane, "重复选择当前身份和无效身份均不刷新页面")
        let countBeforeStale = tool.tabs.count
        staleTitle?("过期页面")
        stalePopup?(url + "stale")
        staleEngine?(url + "stale")
        dispatchEvents(for: 0.1)
        check(tool.tabs.count == countBeforeStale && identityTab.pane === workPane
                && identityTab.title != "过期页面", "切换前页面的延迟回调不能干扰新身份")
        workPane.onOpenNewWindow?(url + "identity-popup")
        check(tool.pane?.profile == otherIdentity.token && loaded(tool.pane!, at: url + "identity-popup"),
              "后台标签打开的链接继承来源身份而非当前所选身份")
        tool.selectTab(accountTab.id)
        settings.webProfiles[0].name = "个人身份"
        tool.updateSettings(settings)
        check(accountTab.profileName == "个人身份" && accountTab.pane === personalPane,
              "身份重命名同步到已有标签且不刷新页面")
        if let path = ProcessInfo.processInfo.environment["TEXO_FLOATING_BROWSER_SHOT"],
           let view = panel.contentView {
            view.layoutSubtreeIfNeeded(); dispatchEvents(for: 0.1)
            if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: rep)
                if let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: path))
                    print("✓ 多身份浏览器画在 \(path)")
                }
            }
        }
        settings.webProfiles.removeAll { $0.id == otherIdentity.id }
        tool.updateSettings(settings)
        check(identityTab.pane.profile == nil && identityTab.pane !== workPane
                && tool.tabs.allSatisfy { $0.pane.profile != otherIdentity.token },
              "删除身份将使用它的所有标签切回默认身份")
        check(accountTab.pane === personalPane && tool.selectedTabID == accountTab.id,
              "删除其他身份不干扰当前标签及其登录页面")
        settings.webProfiles = []
        tool.updateSettings(settings)
        for id in tool.tabs.map(\.id) { tool.closeTab(id) }
        check(tool.newTab(url: url).pane.profile == nil, "来源身份被删除后新标签使用默认身份")

        let model = WorkspaceModel()
        let managed = model.floatingBrowser
        defer { managed.discard() }
        let managedTab = managed.newTab(url: WebAddress.blank)
        let created = managed.createProfile(name: " 新身份 ", for: managedTab.id)
        check(created != nil && created?.name == "新身份"
                && managedTab.pane.profile == created?.token
                && model.settings.webProfiles.contains { $0.id == created?.id },
              "浏览器中新建身份立即保存到应用设置并用于当前标签")
        if let created {
            model.renameWebProfile(created.id, to: "已改名")
            check(managedTab.profileName == "已改名", "应用设置中的身份重命名同步到悬浮浏览器")
            model.settings.removeWebProfile(created.id)
            check(managedTab.pane.profile == nil, "应用设置删除身份同步回退悬浮标签")
        }

        model.settings.webProfiles = [identity, otherIdentity]
        let destination = WindowState()
        model.windowCoordinator.host(for: destination).bindWindow(first.window, owner: destination.id)
        func session(_ id: String, profile: String?) -> Session {
            var record: [String: Any] = ["id": id, "kind": "web", "url": url,
                "title": id, "state": "idle", "liveness": "restorable"]
            record["profile"] = profile
            return try! JSONDecoder().decode(Session.self, from: JSONSerialization.data(withJSONObject: record))
        }
        let source = session("browser-handoff", profile: profile)
        let defaultSource = session("browser-handoff-default", profile: nil)
        model.ingestForProbe([source, defaultSource])
        defer { model.removeForProbe(source.id); model.removeForProbe(defaultSource.id) }
        model.prepareWebPane(for: source)
        guard let sourcePane = model.webPane(for: source) else { return false }
        sourcePane.load(url + "handoff")
        guard loaded(sourcePane, at: url + "handoff") else { return false }
        _ = evaluate("document.cookie='handoff=source;path=/';localStorage.setItem('handoff','source');window.kept='source'", sourcePane)
        let menu = RowContextMenu.makeMenu(
            row: Tree.Row(node: .session(source), depth: 0), model: model, window: destination)
        let index = menu.indexOfItem(withTitle: L10n.tr("Open in Global Browser"))
        check(index >= 0, "网页 tab 右键菜单提供在全局浏览器打开")
        let countBeforeOpen = managed.tabs.count
        if index >= 0 { menu.performActionForItem(at: index) }
        guard let opened = managed.selectedTab else { return false }
        check(managed.tabs.count == countBeforeOpen + 1 && managed.isShown(in: destination)
                && managed.window?.parent === first.window,
              "菜单点击在发起窗口展示全局浏览器并只新增一个标签")
        check(opened.pane.profile == profile && opened.profileName == identity.name
                && opened.pane.engine == sourcePane.engine && loaded(opened.pane, at: url + "handoff"),
              "打开来源当前地址并沿用其身份和内核，而非全局浏览器所选身份")
        check((evaluate("document.cookie", opened.pane) as? String)?.contains("handoff=source") == true
                && evaluate("localStorage.getItem('handoff')", opened.pane) as? String == "source",
              "来源网页与全局浏览器真实共享该身份的 Cookie 和本地存储")
        check(model.webPane(for: source) === sourcePane
                && evaluate("window.kept", sourcePane) as? String == "source"
                && managed.tabs.contains { $0 === managedTab },
              "来源页面运行状态及全局浏览器已有标签保留")
        model.openInFloatingBrowser(defaultSource, in: destination)
        check(managed.pane?.profile == nil && managed.tabs.count == countBeforeOpen + 2
                && managed.pane.map { loaded($0, at: url) } == true
                && (evaluate("document.cookie", managed.pane!) as? String)?.contains("handoff=source") == false,
              "未加载的默认身份网页不会继承全局浏览器当前的命名身份或登录数据")

        guard let agent = ProbeSupport.fakeSession(
            id: "agent-documents", socket: "/tmp/texo-probe-agent-docs.sock", pid: 8,
            kind: .agentStream(), title: "实现文档功能"
        ) else { return false }
        model.ingestForProbe([agent])
        defer { model.removeForProbe(agent.id) }
        model.preparePanel(for: agent)
        guard let stream = model.agentStreamModel(for: agent) else { return false }
        stream.composer.draft = "已有草稿"
        let agentMenu = RowContextMenu.makeMenu(
            row: Tree.Row(node: .session(agent), depth: 0), model: model, window: destination)
        let documentsIndex = agentMenu.indexOfItem(withTitle: L10n.tr("Open Document"))
        check(documentsIndex >= 0, "Agent 会话菜单提供任务文档入口")
        if documentsIndex >= 0 { agentMenu.performActionForItem(at: documentsIndex) }
        check(managed.referenceAgentSessionID == agent.id && managed.isShown(in: destination),
              "文档浏览器记住来源 Agent，不创建独立网页会话")
        check(managed.selectedTab?.agentSessionID == agent.id
                && model.agentDocuments(for: agent.id).contains { $0.floatingTabID == managed.selectedTab?.id },
              "查阅中的页面立即归属当前 Agent，并出现在资料投影")
        managed.pane?.load(url)
        guard let associatedPane = managed.pane, loaded(associatedPane, at: url) else { return false }
        _ = evaluate("""
            const range = document.createRange();
            range.selectNodeContents(document.querySelector('h1'));
            const selection = window.getSelection();
            selection.removeAllRanges();
            selection.addRange(range);
            """, associatedPane)
        managed.referenceCurrentPage()
        check(ProbeSupport.waitFor(timeout: 5) {
            stream.composer.draft.contains("参考文档：临时浏览器")
        }, "当前文档和真实选区写入来源 Agent 草稿")
        check(stream.composer.draft.hasPrefix("已有草稿\n\n参考文档：临时浏览器\n\(url)")
                && stream.composer.draft.contains("> 临时浏览器")
                && stream.messages.isEmpty && !managed.isVisible,
              "引用保留原草稿，包含链接和选中文字，不自动发送并返回会话")
        let associatedTabCount = managed.tabs.count
        model.openDocuments(for: agent.id, in: destination)
        check(managed.tabs.count == associatedTabCount && managed.selectedTab?.agentSessionID == agent.id,
              "重新进入同一 Agent 文档复用原标签，不重复创建")
        let relatedTab = managed.newTab()
        relatedTab.pane.load(url + "two")
        check(relatedTab.agentSessionID == agent.id && loaded(relatedTab.pane, at: url + "two"),
              "从 Agent 文档新建的标签继承相同归属")
        model.openDocuments(for: agent.id, in: destination)
        check(managed.selectedTabID == relatedTab.id,
              "重新打开当前 Agent 文档保留所选标签")
        managed.closeTab(relatedTab.id)
        check(managed.onSave != nil, "悬浮浏览器已连接持久资料保存")
        var saved: FloatingBrowserSave?
        managed.onSave = { saved = $0 }
        managed.saveCurrentPage()
        check(saved?.url == url && saved?.profile == nil && saved?.agentSessionID == agent.id
                && !managed.isVisible,
              "存为资料保留当前地址、浏览身份和来源 Agent，并返回会话")
        model.toggleFloatingBrowser(in: destination)
        check(managed.referenceAgentSessionID == agent.id,
              "普通入口也按当前标签自己的归属确定引用目标")
        return ok
    }

    @MainActor
    private final class ResultBox { var done = false; var value: Any? }
    @MainActor
    private static func evaluate(_ script: String, _ pane: WebPane) -> Any? {
        let box = ResultBox()
        guard let web = pane.chromiumView else { return nil }
        web.evaluateJavaScript(script) { value, error in
            if let error { print("  ! Chromium script: \(error)") }
            box.value = value; box.done = true
        }
        _ = ProbeSupport.waitFor(timeout: 5) { box.done }
        return box.value
    }
    @MainActor
    private static func loaded(_ pane: WebPane, at url: String) -> Bool {
        ProbeSupport.waitFor(timeout: 15) {
            guard !pane.isLoading, pane.currentURL == url, pane.failure == nil else { return false }
            return pane.chromiumView?.hasBrowser == true && pane.chromiumView?.currentURL == url
                && pane.chromiumView?.isLoading == false && pane.chromiumView?.title.isEmpty == false
        }
    }
    @MainActor
    private static func dispatchEvents(for duration: TimeInterval) {
        let end = Date().addingTimeInterval(duration)
        while Date() < end {
            if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01),
                                           inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.001))
        }
    }
    @MainActor
    private struct Fixture {
        let window: NSWindow
        let owner = WindowState()
        let nativeHost = WorkspaceWindowHost()
        let input = NSTextView()
        init(draft: String) {
            input.string = draft
            input.isRichText = false
            window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 1100, height: 760),
                styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.contentView = input
            nativeHost.bindWindow(window, owner: UUID())
            window.makeKeyAndOrderFront(nil)
            window.makeFirstResponder(input)
        }
    }
}

final class FloatingBrowserProbeServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "ctx.probe.floating-browser.http")
    private let lock = NSLock()
    private var assignedPort: UInt16 = 0
    var port: UInt16 { lock.lock(); defer { lock.unlock() }; return assignedPort }
    init?() {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        guard let listener = try? NWListener(using: parameters) else { return nil }
        self.listener = listener
        listener.stateUpdateHandler = { [weak self] state in
            guard let self, case .ready = state, let port = listener.port else { return }
            self.lock.lock(); self.assignedPort = port.rawValue; self.lock.unlock()
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            self.serve(connection, received: Data())
        }
        listener.start(queue: queue)
    }
    func stop() { listener.cancel() }
    private func serve(_ connection: NWConnection, received: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] bytes, _, done, error in
            guard let self else { return }
            var data = received
            if let bytes { data.append(bytes) }
            guard let request = String(data: data, encoding: .utf8), request.contains("\r\n\r\n") else {
                if done || error != nil { connection.cancel() } else { self.serve(connection, received: data) }
                return
            }
            let title = request.hasPrefix("GET /two ") ? "第二页" : "临时浏览器"
            let html = """
            <!doctype html><meta charset="utf-8"><title>\(title)</title>
            <style>body{background:#181a1e;color:#eef1f5;font:18px system-ui;padding:32px}input{font:inherit;padding:10px}section{height:2200px}</style>
            <h1>\(title)</h1><input id="draft" placeholder="页面中的草稿"><section>滚动后收起，回来接着看。</section>
            <script>window.token=String(Math.random());</script>
            """
            let body = Data(html.utf8)
            let header = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(header.utf8) + body,
                completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}
