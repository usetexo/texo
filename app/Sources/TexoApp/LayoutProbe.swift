import AppKit
import TexoCore
import Foundation
import SwiftUI

///
/// ```sh
/// TEXO_PROBE=layout app/.build/debug/Context
/// ```
///
///
enum LayoutProbe {
    private static let size = NSSize(width: 250, height: 600)

    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }

        let home = ProbeSupport.claimProbeRoot()
        defer { ProbeSupport.releaseProbeRoot(home) }

        let model = WorkspaceModel()
        defer { model.stop() }
        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: size.width, height: size.height),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        let hosting = NSHostingView(rootView: SidebarView(model: model))
        hosting.frame = NSRect(origin: .zero, size: size)
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.3))

        guard let shot = Bitmap(view: hosting) else {
            print("✗ 侧栏画不出来")
            return false
        }
        check(shot.width > 0 && shot.height > 0, "侧栏摆得出来", "\(shot.width)×\(shot.height)")

        let background = shot.pixel(x: 2, y: shot.height / 2)

        // Measure the mounted entry, including the actual glyphs inside both fills.
        let scale = shot.scale
        guard let entry = SidebarScrollCostProbe.descendants(hosting).compactMap({ $0 as? SidebarNewEntryView }).first,
              let newIcon = entry.newButton.iconImage, entry.openButton.iconImage != nil else {
            print("✗ Missing sidebar creation controls")
            return false
        }
        let new = entry.newButton.convert(entry.newButton.bounds, to: nil)
        let open = entry.openButton.convert(entry.openButton.bounds, to: nil)
        let top = size.height - new.maxY
        let inset = SidebarNativeMetrics.inset
        let aligned = top == AppTheme.topBarHeight + 2 && new.height == 28 && open.height == 28
            && new.minY == open.minY && new.minX == inset && open.maxX == size.width - inset
            && open.width == 32 && open.minX - new.maxX == 4
        check(aligned, "New and Open Project span the fixed row below the top bar", "\(new), \(open)")
        guard aligned else { return false }
        func ink(in rect: CGRect) -> ClosedRange<Int>? {
            let fill = shot.pixel(x: Int((rect.minX + 4) * scale), y: Int((top + 14) * scale))
            guard shot.differs(x: Int((rect.minX + 4) * scale), y: Int((top + 14) * scale), from: background)
            else { return nil }
            let columns = (Int((rect.minX + 3) * scale)..<Int((rect.maxX - 3) * scale)).filter { x in
                (Int((top + 5) * scale)..<Int((top + 23) * scale)).contains { y in
                    shot.differs(x: x, y: y, from: fill)
                }
            }
            guard let first = columns.first, let last = columns.last else { return nil }
            return first...last
        }
        guard let plus = ink(in: new), let project = ink(in: open) else {
            print("✗ Missing New or Open Project ink")
            return false
        }
        check(abs(CGFloat(plus.lowerBound) / scale - inset - SidebarNativeMetrics.lead) <= 2
              && CGFloat(plus.count) / scale > newIcon.size.width + entry.newButton.spacing
              && entry.newButton.titleText == L10n.tr("New"), "New icon and title start at the row inset")
        check(abs(CGFloat(project.lowerBound + project.upperBound + 1) / (2 * scale) - open.midX) <= 2
              && entry.openButton.titleText.isEmpty, "Open Project is a centered icon")

        // The rounded button fill starts two points below the bar. Check every
        // scanline through the gap, excluding the fill itself.
        let hairline = (Int((AppTheme.topBarHeight - 4) * scale)..<Int(top * scale)).first { y in
            let run = shot.longestRun(row: y, differingFrom: background)
            return run.to - run.from > shot.width / 2
        }
        check(hairline == nil, "侧栏顶栏底下不画横线（设计 v3.0）",
              hairline.map { "y=\(CGFloat($0) / scale)" } ?? "")

        let icons = iconClusters(in: shot, band: AppTheme.topBarHeight)
        check(
            icons.count == 3 && icons.first.map { CGFloat($0.to - $0.from) / scale > 60 } == true,
            "顶栏是一颗「搜索或运行…」框、快捷终端和快捷浏览器两颗入口，没有额外加号或设置齿轮",
            "数出来 \(icons.count) 颗，在 "
                + icons.map { "\(Int(CGFloat($0.from) / scale))–\(Int(CGFloat($0.to) / scale))" }
                    .joined(separator: "、")
        )


        let styled = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 400, height: 300),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        styled.titlebarAppearsTransparent = true
        styled.titleVisibility = .hidden
        if let button = styled.standardWindowButton(.closeButton),
           let frame = button.superview?.convert(button.frame, to: nil),
           let content = styled.contentView {
            let centerFromTop = content.frame.height - frame.midY
            let expectedCenter = AppTheme.topBarHeight / 2 + MacShell.inset
            let drift = abs(centerFromTop - expectedCenter)

            WindowButtons.align(in: styled)
            func lightCenter() -> CGFloat? {
                guard let button = styled.standardWindowButton(.closeButton),
                      let frame = button.superview?.convert(button.frame, to: nil),
                      let content = styled.contentView
                else { return nil }
                return content.frame.height - frame.midY
            }
            if let aligned = lightCenter() {
                check(
                    abs(aligned - expectedCenter) <= 1,
                    "交通灯摆到了顶栏正中（AppKit 默认差 \(String(format: "%.0f", drift)) 点）",
                    "摆完还在 \(String(format: "%.1f", aligned)) 点处，中线在 "
                        + "\(expectedCenter) 点"
                )
            } else {
                check(false, "摆完还问得到灯的位置")
            }

            styled.setFrame(
                NSRect(x: -10_000, y: -10_000, width: 520, height: 380), display: false
            )
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.2))
            WindowButtons.align(in: styled)
            if let resized = lightCenter() {
                check(
                    abs(resized - expectedCenter) <= 1,
                    "改完窗口大小，灯仍然在顶栏正中",
                    "变成了 \(String(format: "%.1f", resized)) 点 —— 重新布局把它放回去了"
                )
            } else {
                check(false, "改完大小还问得到灯的位置")
            }

            if let zoom = styled.standardWindowButton(.zoomButton),
               let lights = zoom.superview?.convert(zoom.frame, to: nil)
            {
                let narrow = NSSize(width: 220, height: 300)
                let narrowHost = NSHostingView(rootView: SidebarView(model: model))
                narrowHost.frame = NSRect(origin: .zero, size: narrow)
                let narrowWindow = NSWindow(
                    contentRect: NSRect(
                        x: -10_000, y: -10_000, width: narrow.width, height: narrow.height
                    ),
                    styleMask: [.titled], backing: .buffered, defer: false
                )
                narrowWindow.contentView = narrowHost
                narrowWindow.makeKeyAndOrderFront(nil)
                narrowHost.layoutSubtreeIfNeeded()
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.3))

                if let narrowShot = Bitmap(view: narrowHost),
                   let first = iconClusters(in: narrowShot, band: AppTheme.topBarHeight).first
                {
                    let iconLeft = CGFloat(first.from) / narrowShot.scale + MacShell.inset
                    check(
                        iconLeft > lights.maxX,
                        "侧栏收到最窄（\(Int(narrow.width)) 点）时，这排图标仍然没压到交通灯上",
                        "最左那颗从 \(Int(iconLeft)) 点起画，灯的右边缘在 "
                            + "\(Int(lights.maxX)) 点 —— 顶栏再加按钮得先给灯让路"
                    )
                } else {
                    check(false, "最窄的侧栏也画得出那排图标")
                }
            } else {
                check(false, "问得到最右那颗灯的位置")
            }
        } else {
            check(false, "问得到交通灯的位置")
        }

        //
        let wide = NSSize(width: 1200, height: 700)
        let wideWindow = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: wide.width, height: wide.height),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        let welcome = NSHostingView(rootView: WelcomeView(
            model: model, recentSessions: model.recentSessions,
            directory: model.localDirectory(for: nil)
        ))
        wideWindow.contentView = welcome
        wideWindow.makeKeyAndOrderFront(nil)
        welcome.layoutSubtreeIfNeeded()
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.3))

        if let rep = welcome.bitmapImageRepForCachingDisplay(in: welcome.bounds) {
            welcome.cacheDisplay(in: welcome.bounds, to: rep)
            if let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: "/tmp/texo-welcome.png"))
                print("  （这一屏画在 /tmp/texo-welcome.png）")
            }
        }
        let blank = WelcomeView.quickStarts.filter { $0.icon.image == nil }.map(\.label)
        check(blank.isEmpty, "「开始」每一颗都画得出图标", "空着的：\(blank)")
        let fakes: [Session] = [
            (#""kind":"agent_stream","command":["texo","claude-app"],"liveness":"hosted","socket":"/tmp/x""#, "修首页"),
            (#""kind":"agent_stream","command":["texo","codex-app"],"liveness":"hosted","socket":"/tmp/x""#, "查滚动卡顿"),
            (#""kind":"terminal","command":["claude"],"cwd":"/tmp","liveness":"hosted","socket":"/tmp/x""#, "Claude Code"),
            (#""kind":"terminal","command":[],"cwd":"/tmp","liveness":"hosted","socket":"/tmp/x""#, "zsh"),
        ].enumerated().compactMap { index, pair in
            let json = #"{"id":"welcome-\#(index)","title":"\#(pair.1)","cwd":"/tmp","state":"idle",\#(pair.0)}"#
            return try? JSONDecoder().decode(Session.self, from: Data(json.utf8))
        }
        check(fakes.count == 4, "拼得出四条假会话", "只拼出 \(fakes.count) 条")
        let withRecent = NSHostingView(rootView: WelcomeView(
            model: model, recentSessions: fakes,
            directory: NSHomeDirectory() + "/projects/sample"
        ))
        wideWindow.contentView = withRecent
        withRecent.layoutSubtreeIfNeeded()
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.3))
        if let rep = withRecent.bitmapImageRepForCachingDisplay(in: withRecent.bounds) {
            withRecent.cacheDisplay(in: withRecent.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: "/tmp/texo-welcome-recent.png"))
            print("  （带最近会话的那一屏画在 /tmp/texo-welcome-recent.png）")
        }
        wideWindow.contentView = welcome
        if let shot = Bitmap(view: welcome) {
            let background = shot.pixel(x: 2, y: 2)
            let card = shot.blocks(differingFrom: background)
                .filter { $0.height >= Int(30 * shot.scale) }
                .max(by: { $0.to - $0.from < $1.to - $1.from })
            if let card {
                let left = CGFloat(card.from) / shot.scale
                let right = wide.width - CGFloat(card.to + 1) / shot.scale
                check(
                    abs(left - right) <= 2,
                    "窗口拉宽之后内容仍然居中，留白往两边匀",
                    "左边留白 \(Int(left)) 点、右边 \(Int(right)) 点 —— 差 \(Int(abs(left - right))) 点"
                )
            } else {
                check(false, "找得到「最近会话」那张卡")
            }
        } else {
            check(false, "这一屏摆得出来")
        }
        let web = WebPane(sessionID: "layout-probe", url: WebAddress.blank)
        let toolbar = NSHostingView(rootView: WebPaneView(pane: web))
        toolbar.frame = NSRect(x: 0, y: 0, width: 700, height: 400)
        let webWindow = NSWindow(
            contentRect: toolbar.frame, styleMask: [.titled],
            backing: .buffered, defer: false
        )
        webWindow.contentView = toolbar
        webWindow.makeKeyAndOrderFront(nil)
        toolbar.layoutSubtreeIfNeeded()
        ProbeSupport.settle(0.3)

        if let rep = toolbar.bitmapImageRepForCachingDisplay(in: toolbar.bounds) {
            toolbar.cacheDisplay(in: toolbar.bounds, to: rep)
            if let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: "/tmp/texo-webbar.png"))
            }
        }
        func findBar(_ view: NSView) -> NativeWebToolbar? {
            if let bar = view as? NativeWebToolbar { return bar }
            for child in view.subviews {
                if let bar = findBar(child) { return bar }
            }
            return nil
        }
        if let bar = findBar(toolbar), let field = bar.subviews.compactMap({ $0 as? NSTextField }).first(where: { $0.isEditable }) {
            check(bar.bounds.height == AppTheme.topBarHeight && abs(field.frame.midY - bar.bounds.midY) <= 1,
                  "网页工具栏和侧栏顶栏等高，地址框居中", "bar=\(bar.bounds) field=\(field.frame)")
            check(field.currentEditor() != nil, "空白页自动聚焦地址栏", "field=\(field.frame)")
            var submissions = 0
            web.onManualNavigation = { submissions += 1 }
            if let editor = field.currentEditor() as? NSTextView {
                editor.selectAll(nil)
                editor.insertText(WebAddress.blank, replacementRange: editor.selectedRange())
                check(web.address == WebAddress.blank, "地址编辑同步到当前标签")
                editor.insertNewline(nil)
            }
            ProbeSupport.settle(0.1)
            check(submissions == 1, "回车只提交一次导航", "次数=\(submissions)")
            web.address = "www.example.com"
            ProbeSupport.settle(0.1)
            check(field.stringValue == web.address, "地址栏跟随页面地址更新")
            var closed = false
            let page = UIGallery.session(web.sessionID, "Example", kind: .webPage(WebAddress.blank))
            model.ingestForProbe([page])
            let session = WebSessionMenu(session: page, model: model)
            toolbar.rootView = WebPaneView(pane: web, profileName: "Long profile name", engineLabel: "Chromium",
                                           onCloseColumn: { closed = true }, sessionMenu: session)
            ProbeSupport.settle(0.2)
            for width: CGFloat in [112, 180, 240, 300, 370, 440, 560, 680, 1100] {
                webWindow.setContentSize(NSSize(width: width, height: 400))
                toolbar.layoutSubtreeIfNeeded()
                ProbeSupport.settle(0.05)
                let plates = bar.subviews.compactMap { $0 as? MacToolbarPlate }
                    .filter { !$0.isHidden }.sorted { $0.frame.minX < $1.frame.minX }
                let inset = plates.allSatisfy { bar.bounds.contains($0.frame) && $0.frame.height == MacShell.toolGroupHeight }
                let separated = zip(plates, plates.dropFirst()).allSatisfy { $0.frame.maxX < $1.frame.minX }
                check(abs(bar.bounds.width - width) < 1 && inset && separated && field.frame.width >= 24,
                      "网页顶栏 \(Int(width)) 点下分组不重叠，地址框可用", "bar=\(bar.bounds) field=\(field.frame)")
                if width == 370 {
                    let buttons = bar.subviews.compactMap { $0 as? NativeCustomButton }.filter { !$0.isHidden }
                    let original = MenuAnchor.present
                    var menu: NSMenu?
                    MenuAnchor.present = { shown, _ in menu = shown }
                    buttons.first { $0.identifier?.rawValue == "web-tools" }?.performClick(nil)
                    MenuAnchor.present = original
                    let titles = menu?.items.map(\.title) ?? []
                    let openTitle = L10n.tr("Open in default browser")
                    let debugTitle = L10n.tr("Web developer tools")
                    check(titles.contains(openTitle) && titles.contains(debugTitle),
                          "窄栏保留外部打开和开发者工具", "\(titles)")
                    buttons.first { $0.identifier?.rawValue == "web-collapse" }?.performClick(nil)
                    check(closed, "窄栏收起按钮可用")
                }
            }
            if let env = bar.subviews.compactMap({ $0 as? NativeBrowserEnvironmentButton }).first,
               let sessionButton = bar.subviews.compactMap({ $0 as? NativeSessionMenuButtonView }).first {
                let title = L10n.tr("Browser Environment")
                let menu = sessionButton.makeSessionMenu()
                let index = menu?.indexOfItem(withTitle: title) ?? -1
                check(env.isHidden && index >= 0, "网页空闲时仅从会话菜单进入浏览器环境")
                if index >= 0 {
                    menu?.performActionForItem(at: index)
                    ProbeSupport.settle(0.25)
                    check(env.popover?.isShown == true, "网页菜单能打开浏览器环境面板")
                    env.popover?.performClose(nil)
                    ProbeSupport.settle(0.2)
                }
                let store = model.browserEnvironments
                do {
                    let item = try store.register(name: "Example", session: page.id, profile: nil, engine: "chromium")
                    try store.bind(actor: "probe-agent", environment: item.id)
                    bar.layoutSubtreeIfNeeded()
                    check(env.isHidden, "网页登记和绑定不显示接管按钮")
                    func acquire(_ seconds: Int) throws -> BrowserEnvironmentStore.Lease {
                        try store.acquire(item.id, actor: "probe-agent", seconds: seconds, now: Date().timeIntervalSince1970 * 1000)
                    }
                    let first = try acquire(30)
                    for width: CGFloat in [112, 180, 370, 1100] {
                        webWindow.setContentSize(NSSize(width: width, height: 400))
                        ProbeSupport.settle(0.05)
                        bar.layoutSubtreeIfNeeded()
                        let unobstructed = bar.subviews.allSatisfy {
                            $0 === env || $0.isHidden || $0 is MacToolbarPlate || !$0.frame.intersects(env.frame)
                        }
                        check(!env.isHidden && env.frame.width >= MacControl.minimumTarget && unobstructed && field.frame.width >= 24,
                              "网页占用时 \(Int(width)) 点可直接接管", "button=\(env.frame) field=\(field.frame)")
                        if width == 112 {
                            let original = MenuAnchor.present
                            var tools: NSMenu?
                            MenuAnchor.present = { shown, _ in tools = shown }
                            let more = bar.subviews.first { $0.identifier?.rawValue == "web-tools" } as? NativeCustomButton
                            more?.performClick(nil)
                            MenuAnchor.present = original
                            check(tools?.item(withTitle: title) != nil, "网页极窄菜单保留浏览器环境入口")
                        }
                    }
                    try store.release(item.id, actor: first.actor, token: first.token, now: Date().timeIntervalSince1970 * 1000)
                    bar.layoutSubtreeIfNeeded()
                    check(env.isHidden, "网页释放后隐藏接管按钮")
                    _ = try acquire(1)
                    ProbeSupport.settle(1.2)
                    bar.layoutSubtreeIfNeeded()
                    check(env.isHidden, "网页占用自然到期后隐藏接管按钮")
                    let activeLease = try acquire(1)
                    try store.begin(item.id, actor: activeLease.actor, token: activeLease.token, now: Date().timeIntervalSince1970 * 1000)
                    ProbeSupport.settle(1.2)
                    bar.layoutSubtreeIfNeeded()
                    check(!env.isHidden, "网页占用到期但操作未结束时仍能接管")
                    store.finish(item.id)
                    bar.layoutSubtreeIfNeeded()
                    check(env.isHidden, "网页最后一个操作结束后隐藏接管按钮")
                    _ = try acquire(30)
                    bar.layoutSubtreeIfNeeded()
                    let button = env.subviews.first as? NativeCustomButton
                    button?.performClick(nil)
                    bar.layoutSubtreeIfNeeded()
                    check(store.isPaused(item.id) && store.leases[item.id] == nil && env.isHidden, "网页一键接管暂停操作并撤销占用")
                    try store.remove(item.id, now: Date().timeIntervalSince1970 * 1000)
                } catch {
                    check(false, "网页环境占用和接管", error.localizedDescription)
                }
            } else {
                check(false, "网页环境菜单和接管控件已安装")
            }
            if ProcessInfo.processInfo.environment["TEXO_WEBBAR_IDLE_PROBE"] == "1" {
                print("web-toolbar idle pid=\(ProcessInfo.processInfo.processIdentifier)")
                fflush(nil)
                ProbeSupport.settle(16)
            }
            webWindow.orderOut(nil)
        } else {
            check(false, "网页工具栏和地址框摆得出来")
        }

        //
        if let session = ProbeSupport.fakeSession(id: "hit-probe", socket: "/tmp/hit.sock", pid: 1) {
            let rowSize = NSSize(width: 250, height: RowView.rowHeight)
            func rowHost(_ session: Session, showsClose: Bool, width: CGFloat = 250) -> NSHostingView<some View> {
                let row = SessionRow(
                    bits: model.rowSnapshot(
                        Tree.Row(node: .session(session), depth: 0), in: model.activeWindow
                    ).session ?? .empty,
                    session: session, machineLabel: nil, model: model, favicons: model.favicons,
                    changeCount: 0, pendingCount: 0, expanded: false, showsClose: showsClose,
                    toggleExpanded: {}, badgeBackdrop: AppTheme.sidebar
                )
                .padding(.horizontal, 7)
                .frame(width: width, height: rowSize.height)
                .background(AppTheme.sidebar)
                let host = NSHostingView(rootView: row)
                host.frame = NSRect(x: 0, y: 0, width: width, height: rowSize.height)
                let window = NSWindow(
                    contentRect: NSRect(
                        x: -10_000, y: -10_000, width: width, height: rowSize.height
                    ),
                    styleMask: [.titled], backing: .buffered, defer: false
                )
                window.contentView = host
                window.makeKeyAndOrderFront(nil)
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.2))
                return host
            }

            let closeHost = rowHost(session, showsClose: true)
            if let rep = closeHost.bitmapImageRepForCachingDisplay(in: closeHost.bounds) {
                closeHost.cacheDisplay(in: closeHost.bounds, to: rep)
                if let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: "/tmp/texo-row.png"))
                    print("  （行尾这颗画在 /tmp/texo-row.png）")
                }
            }
            if let shot = Bitmap(view: closeHost) {
                let background = shot.pixel(x: 2, y: shot.height / 2)
                let chip = shot.lastRun(row: shot.height / 2, differingFrom: background)
                let width = CGFloat(chip.to - chip.from + 1) / shot.scale
                check(
                    abs(width - RowView.trailingSlot) <= 2,
                    "行尾那颗 ✕ 的底衬有 \(Int(RowView.trailingSlot)) 点宽，"
                        + "不是缩回字形那十来点",
                    "实测 \(String(format: "%.1f", width)) 点"
                )
                let height = shot.runHeight(column: (chip.from + chip.to) / 2, differingFrom: background)
                check(
                    CGFloat(height) / shot.scale >= RowView.trailingSlot - 2,
                    "底衬也有 \(Int(RowView.trailingSlot)) 点高",
                    "实测 \(String(format: "%.1f", CGFloat(height) / shot.scale)) 点"
                )

                if let agent = ProbeSupport.fakeSession(
                    id: "dot-probe", socket: "/tmp/hit.sock", pid: 1, kind: .claude
                ), let idle = Bitmap(view: rowHost(agent, showsClose: false)) {
                    let dot = idle.lastRun(
                        row: idle.height / 2, differingFrom: idle.pixel(x: 2, y: idle.height / 2)
                    )
                    let chipCenter = CGFloat(chip.from + chip.to) / 2 / shot.scale
                    let dotCenter = CGFloat(dot.from + dot.to) / 2 / idle.scale
                    check(
                        abs(chipCenter - dotCenter) <= 1.5,
                        "✕ 和它替下去的状态点中心对齐，光标靠近时目标不挪窝",
                        "✕ 在 \(String(format: "%.1f", chipCenter)) 点、"
                            + "状态点在 \(String(format: "%.1f", dotCenter)) 点"
                    )
                } else {
                    check(false, "没按住 hover 的那一行也摆得出来")
                }
            } else {
                check(false, "单独一行摆得出来")
            }

            //
            let hit = NSHostingView(
                rootView: RowTrailingIcon {
                    Image(systemName: "xmark").font(.system(size: 11, weight: .medium))
                }
            ).fittingSize
            check(
                abs(hit.width - RowView.trailingSlot) <= 0.5
                    && abs(hit.height - RowView.rowHeight) <= 0.5,
                "而能点的那块是 \(Int(RowView.trailingSlot))×\(Int(RowView.rowHeight)) 点 —— "
                    + "吃满行高，上下没打中的余量也算在它头上",
                "实测 \(String(format: "%.1f×%.1f", hit.width, hit.height)) 点"
            )
            //
            //
            func trailingSlotEmpty(_ host: NSView) -> Bool? {
                guard let shot = Bitmap(view: host) else { return nil }
                let y = shot.height / 2
                let background = shot.pixel(x: 2, y: y)
                let slotStart = Int((rowSize.width - 7 - RowView.trailingSlot) * shot.scale)
                for x in slotStart..<shot.width where shot.pixel(x: x, y: y) != background {
                    return false
                }
                return true
            }
            func idleSlotEmpty(_ kind: ProbeSupport.FakeKind) -> Bool? {
                guard let s = ProbeSupport.fakeSession(id: "slot", socket: "/tmp/slot.sock", pid: 1, kind: kind)
                else { return nil }
                return trailingSlotEmpty(rowHost(s, showsClose: false))
            }
            check(
                idleSlotEmpty(.web) == true,
                "网页那行的行尾是空的 —— 它的状态只有「页面在加载」一档，闲下来没什么可说",
                "槽里还画着东西"
            )
            check(
                idleSlotEmpty(.file) == true,
                "文件那行同理 —— 它压根没有状态可言",
                "槽里还画着东西"
            )
            // Shell state is visible, but waiting for input is not an agent alert.
            let shellPhases: [(String, StatusSignalView.Phase)] = [
                ("idle", .idle), ("busy", .running), ("waiting", .waitingQuiet), ("exited", .failed)
            ]
            for (state, phase) in shellPhases {
                guard let shell = ProbeSupport.fakeSession(id: "shell", socket: "/tmp/shell.sock", pid: 1,
                    kind: .terminal, state: state, code: state == "exited" ? -1 : nil) else { return false }
                let host = rowHost(shell, showsClose: false)
                let signal = SidebarScrollCostProbe.descendants(host).compactMap { $0 as? StatusSignalView }.first
                check(shell.isShellSession && !shell.wantsAttention && trailingSlotEmpty(host) == false
                      && signal?.accessibilityLabel() == StatusSignalView.label(phase),
                      "Shell shows \(state) without an agent alert")

                // The self-drawn row leaves idle blank and draws a ring alone when busy.
                let native = SidebarNativeRowView(frame: NSRect(origin: .zero, size: rowSize))
                let row = Tree.Row(node: .session(shell), depth: 0)
                native.configure(.row(model.rowSnapshot(row, in: model.activeWindow)), extras: SidebarRowExtras())
                guard let image = Bitmap(view: native) else { return false }
                let center = rowSize.width - SidebarNativeMetrics.inset - SidebarNativeMetrics.pad - SidebarNativeMetrics.trailing / 2
                let dot = image.pixel(x: Int(center * image.scale), y: image.height / 2)
                let ring = native.subviews.contains { $0 is BusyRingLayerView && !$0.isHidden }
                let solid = dot != image.pixel(x: 2, y: image.height / 2)
                check(ring == (state == "busy") && solid == (state == "waiting" || state == "exited"),
                      "Native shell indicator matches \(state)")
            }

            //
            //
            func trailingInk(state: String) -> (center: Bool, any: Bool, halo: Bool)? {
                guard let s = ProbeSupport.fakeSession(
                    id: "slot", socket: "/tmp/slot.sock", pid: 1,
                    kind: .agentStream(), state: state
                ), let shot = Bitmap(view: rowHost(s, showsClose: false)) else { return nil }
                let y = shot.height / 2
                let background = shot.pixel(x: 2, y: y)
                let slotStart = Int((rowSize.width - 7 - RowView.trailingSlot) * shot.scale)
                let slotEnd = min(shot.width, slotStart + Int(RowView.trailingSlot * shot.scale))
                let center = (slotStart + slotEnd) / 2
                func ink(_ x: Int) -> Bool {
                    x > 0 && x < shot.width && shot.pixel(x: x, y: y) != background
                }
                let offset = Int(4.5 * shot.scale)
                return (
                    ink(center),
                    (slotStart..<slotEnd).contains { ink($0) },
                    ink(center - offset) || ink(center + offset)
                )
            }
            if let scheduled = trailingInk(state: "scheduled"),
               let idle = trailingInk(state: "idle"),
               let waiting = trailingInk(state: "waiting") {
                check(
                    scheduled.any && !scheduled.center,
                    "「等定时唤醒」画的是空心环：那一格有东西，但中心是空的",
                    "any=\(scheduled.any) center=\(scheduled.center)"
                )
                check(
                    !scheduled.halo,
                    "而它不带光晕 —— 离中心 4.5 点处不应有墨",
                    "那一圈「在等你」的光晕被画出来了"
                )
                check(idle.center, "对照组：闲置那颗是实心的（中心必须有墨）", "闲置点中心是空的")
                check(waiting.halo, "对照组：「在等你」那颗带光晕（离中心 4.5 点必须有墨）", "光晕没画出来")
            } else {
                check(false, "行尾那一槽的三种点都摆得出来")
            }

            if let loading = ProbeSupport.fakeSession(
                id: "loading", socket: "/tmp/slot.sock", pid: 1, kind: .web, state: "busy"
            ), let shot = Bitmap(view: rowHost(loading, showsClose: false)) {
                let y = shot.height / 2
                let background = shot.pixel(x: 2, y: y)
                let slotStart = Int((rowSize.width - 7 - RowView.trailingSlot) * shot.scale)
                let painted = (slotStart..<shot.width).contains { shot.pixel(x: $0, y: y) != background }
                check(painted, "页面正在加载时那颗又回来了 —— 网页唯一一档会变的状态", "槽里是空的")
            } else {
                check(false, "加载中的那一行摆得出来")
            }

            //
            if let long = ProbeSupport.fakeSession(
                id: "slot-jump", socket: "/tmp/slot.sock", pid: 1, kind: .web,
                title: "一个长到必然被截断的网页标题，用来量标题右边界会不会跟着 hover 挪窝"
            ), let idle = Bitmap(view: rowHost(long, showsClose: false)),
               let hovered = Bitmap(view: rowHost(long, showsClose: true))
            {
                let y = idle.height / 2
                let idleEnd = CGFloat(idle.lastRun(row: y, differingFrom: idle.pixel(x: 2, y: y)).to)
                    / idle.scale
                let hoverBackground = hovered.pixel(x: 2, y: y)
                let close = hovered.lastRun(row: y, differingFrom: hoverBackground)
                let hoverEnd = CGFloat(
                    hovered.lastRun(row: y, differingFrom: hoverBackground, before: close.from).to
                ) / hovered.scale
                check(
                    abs(idleEnd - hoverEnd) <= 1.5,
                    "而那一格仍然占着位置：✕ 冒出来时，网页那行的标题一动不动",
                    "标题右边界从 \(String(format: "%.1f", idleEnd)) 点挪到了 "
                        + "\(String(format: "%.1f", hoverEnd)) 点 —— 空槽没留住宽度"
                )
            } else {
                check(false, "长标题那两行摆得出来")
            }

            //
            func rowShot(_ kind: ProbeSupport.FakeKind) -> Bitmap? {
                guard let s = ProbeSupport.fakeSession(
                    id: "badge-\(rowSize.width)", socket: "/tmp/badge.sock", pid: 1, kind: kind
                ), let row = Tree.rows([.session(s)]).first else { return nil }
                let host = NSHostingView(
                    rootView: RowView(snap: model.rowSnapshot(row, in: model.activeWindow), model: model, indicator: DropIndicator())
                        .frame(width: rowSize.width, height: rowSize.height)
                        .background(AppTheme.sidebar)
                )
                host.frame = NSRect(origin: .zero, size: rowSize)
                let window = NSWindow(
                    contentRect: NSRect(
                        x: -10_000, y: -10_000, width: rowSize.width, height: rowSize.height
                    ),
                    styleMask: [.titled], backing: .buffered, defer: false
                )
                window.contentView = host
                window.makeKeyAndOrderFront(nil)
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.2))
                defer { window.orderOut(nil) }
                return Bitmap(view: host)
            }

            func titleStart(_ shot: Bitmap) -> CGFloat? {
                let y = shot.height / 2
                let background = shot.pixel(x: 2, y: y)
                // Skip the icon and its TUI overlay, including white logo strokes.
                for x in Int(27 * shot.scale)..<shot.width where shot.differs(x: x, y: y, from: background) {
                    guard let color = shot.pixel(x: x, y: y).usingColorSpace(.deviceRGB) else { continue }
                    let low = min(color.redComponent, color.greenComponent, color.blueComponent)
                    let high = max(color.redComponent, color.greenComponent, color.blueComponent)
                    if low > 0.45, high - low < 0.1 {
                        return CGFloat(x) / shot.scale
                    }
                }
                return nil
            }

            if let claude = rowShot(.claude), let codex = rowShot(.codex), let web = rowShot(.web) {
                // Both fixtures are terminal sessions. Inspect the part of the badge
                // that extends past the 16 pt icon into the gap before the title.
                func badgeContrast(_ shot: Bitmap) -> CGFloat {
                    var low: CGFloat = 1
                    var high: CGFloat = 0
                    for y in Int(20 * shot.scale)..<Int(26 * shot.scale) {
                        for x in Int(24 * shot.scale)..<Int(27 * shot.scale) {
                            guard let c = shot.pixel(x: x, y: y).usingColorSpace(.deviceRGB) else { continue }
                            low = min(low, c.greenComponent)
                            high = max(high, c.greenComponent)
                        }
                    }
                    return high - low
                }
                for (name, shot) in [("claude", claude), ("codex", codex)] {
                    check(badgeContrast(shot) > 0.35, name + " 终端角标在图标右下方清晰可见")
                }
                check(badgeContrast(web) < 0.08, "网页那行没有角标")

                if let title = titleStart(claude), let codexTitle = titleStart(codex), let webTitle = titleStart(web) {
                    check(
                        abs(title - webTitle) <= 1.5 && abs(codexTitle - webTitle) <= 1.5,
                        "而且它没占内容的位置：标题仍和网页那行起在同一处",
                        "claude 的标题从 \(String(format: "%.1f", title)) 点起、"
                            + "网页的从 \(String(format: "%.1f", webTitle)) 点起"
                    )
                } else {
                    check(false, "三行的标题都找得到")
                }
                try? web.rep.representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: "/tmp/texo-web-row-icon.png"))
            } else {
                check(false, "三种会话的行都摆得出来")
            }

            //
            func rowWithChanges(_ count: Int, pending: Int? = nil) -> NSHostingView<some View> {
                let row = SessionRow(
                    bits: model.rowSnapshot(
                        Tree.Row(node: .session(session), depth: 0), in: model.activeWindow
                    ).session ?? .empty,
                    session: session, machineLabel: nil, model: model, favicons: model.favicons,
                    changeCount: count, pendingCount: pending ?? count,
                    expanded: false, showsClose: true,
                    toggleExpanded: {}, badgeBackdrop: AppTheme.sidebar
                )
                .padding(.horizontal, 7)
                .frame(width: rowSize.width, height: rowSize.height)
                .background(AppTheme.sidebar)
                let host = NSHostingView(rootView: row)
                host.frame = NSRect(origin: .zero, size: rowSize)
                host.layoutSubtreeIfNeeded()
                return host
            }
            if let withBadge = Bitmap(view: rowWithChanges(3)),
               let without = Bitmap(view: rowWithChanges(0))
            {
                let y = withBadge.height / 2
                let background = withBadge.pixel(x: 2, y: y)
                let close = withBadge.lastRun(row: y, differingFrom: background)
                let badge = withBadge.lastRun(row: y, differingFrom: background, before: close.from)
                check(
                    badge.to > badge.from,
                    "✕ 冒出来之后，那颗数字还在 —— 它是展开改动的开关，不能在要点它的那一刻消失",
                    "行尾只找得到一段东西（✕），数字没画出来"
                )
                check(
                    !without.sameContent(as: withBadge),
                    "没有改动时那颗数字不占位置",
                    "有改动和没改动画出来一模一样"
                )
            } else {
                check(false, "带改动数的那一行摆得出来")
            }

            //
            if let all = Bitmap(view: rowWithChanges(4, pending: 4)),
               let done = Bitmap(view: rowWithChanges(4, pending: 0)),
               let none = Bitmap(view: rowWithChanges(0))
            {
                let y = all.height / 2
                let background = all.pixel(x: 2, y: y)
                func badgeRun(_ bitmap: Bitmap) -> (from: Int, to: Int) {
                    let close = bitmap.lastRun(row: y, differingFrom: background)
                    return bitmap.lastRun(row: y, differingFrom: background, before: close.from)
                }
                let doneBadge = badgeRun(done)
                check(
                    doneBadge.to > doneBadge.from,
                    "全提交完之后徽标还在（剩个箭头）—— 那是展开改动的唯一入口",
                    "行尾只剩 ✕，改动列表再也点不开了"
                )
                check(
                    !done.sameContent(as: none),
                    "「动过 4 个、都提交了」和「一个都没动过」不是同一张脸",
                    "两者画出来一模一样 —— 徽标跟着 pending 一起没了"
                )
                check(ChangeDisclosureBadge(total: 4, pending: 0, expanded: false, toggle: {}).help
                      == L10n.tr("All %lld changed files were committed or reverted. Expand to see them.", 4), "都提交完的徽标说「都提交了」，不再写待看数字")
            } else {
                check(false, "全提交完的那一行摆得出来")
            }

            //
            // Set explicit fixture roles before taking the production row snapshot.
            func fixturePriority(_ p: SidebarLayout.Priority) {
                model.updateLayout(in: model.activeWindow) { $0.priority[session.id] = p == .none ? nil : p }
            }
            func titleBrightness(_ p: SidebarLayout.Priority) -> CGFloat? {
                fixturePriority(p)
                guard let shot = Bitmap(view: rowHost(session, showsClose: false)) else { return nil }
                //
                //
                var brightest: CGFloat = 0
                for y in 0..<shot.height {
                    for x in stride(from: Int(25 * shot.scale), to: Int(50 * shot.scale), by: 1)
                    {
                        let c = shot.pixel(x: x, y: y)
                        brightest = max(brightest, c.usingColorSpace(.deviceRGB)?.brightnessComponent ?? 0)
                    }
                }
                return brightest
            }
            if let low = titleBrightness(.low), let plain = titleBrightness(SidebarLayout.Priority.none) {
                check(
                    low < plain - 0.1,
                    "标了「低」的那一行，标题跟着压暗了 —— 它不只是排得靠后",
                    String(format: "低 %.2f vs 没标 %.2f", low, plain)
                )
            } else {
                check(false, "压暗那两行摆得出来")
            }
            fixturePriority(.none)

            //
            func shot(_ p: SidebarLayout.Priority) -> Bitmap? {
                fixturePriority(p)
                return Bitmap(view: rowHost(session, showsClose: false))
            }
            let shots = SidebarLayout.Priority.allCases.map { ($0, shot($0)) }
            fixturePriority(.none)

            for (i, (a, sa)) in shots.enumerated() {
                for (b, sb) in shots.dropFirst(i + 1) {
                    guard let sa, let sb else { continue }
                    check(
                        !sa.sameContent(as: sb),
                        "「\(a.label)」和「\(b.label)」画出来不是同一张"
                    )
                }
            }

            //
            //
            func ink(_ p: SidebarLayout.Priority) -> (r: CGFloat, g: CGFloat, b: CGFloat)? {
                guard let s = shots.first(where: { $0.0 == p })?.1 else { return nil }
                let box = NSRect(
                    x: 25 * s.scale, y: 0,
                    width: (rowSize.width - RowView.trailingSlot - 25) * s.scale,
                    height: CGFloat(s.height)
                )
                guard let c = mostSaturated(in: s.rep, rect: box)?.usingColorSpace(.deviceRGB)
                else { return nil }
                return (c.redComponent, c.greenComponent, c.blueComponent)
            }
            if let hi = ink(.high), let mid = ink(.normal), let lo = ink(.low) {
                func show(_ c: (r: CGFloat, g: CGFloat, b: CGFloat)) -> String {
                    String(format: "rgb(%.2f, %.2f, %.2f)", c.r, c.g, c.b)
                }
                check(
                    max(lo.r, lo.g, lo.b) - min(lo.r, lo.g, lo.b) < 0.15,
                    "低优保持低饱和，由下标区分档位", show(lo)
                )
                check(
                    hi.r > hi.b && mid.r > mid.b,
                    "「高」和「中」都在暖端", "高 \(show(hi))、中 \(show(mid))"
                )
                check(
                    hi.g / hi.r < mid.g / mid.r - 0.06,
                    "「高」比「中」更红：珊瑚的绿少于琥珀，两档不会读成同一个色",
                    String(format: "高 g/r=%.2f、中 g/r=%.2f", hi.g / hi.r, mid.g / mid.r)
                )
            } else {
                check(false, "三档的颜色都取得到")
            }

            if let blank = shots.first(where: { $0.0 == .none })?.1 {
                for (p, s) in shots where p != .none {
                    guard let s, s.width == blank.width, s.height == blank.height else {
                        check(false, "「\(p.label)」那一行摆得出来")
                        continue
                    }
                    var rightmost = -1
                    for y in 0..<s.height {
                        for x in ((rightmost + 1)..<s.width).reversed()
                            where s.differs(x: x, y: y, from: blank.pixel(x: x, y: y))
                        {
                            rightmost = max(rightmost, x)
                            break
                        }
                    }
                    check(rightmost >= 0, "标成「\(p.label)」之后行上真的多画了东西")
                    let slot = (rowSize.width - RowView.trailingSlot) * s.scale
                    check(
                        rightmost >= 0 && CGFloat(rightmost) < slot,
                        "「\(p.label)」那枚图标没画进行尾那个轮流换人的槽里",
                        "最靠右的差异在 \(String(format: "%.0f", CGFloat(rightmost) / s.scale)) 点，"
                            + "槽从 \(String(format: "%.0f", slot / s.scale)) 点开始"
                    )
                }
            }

            func narrowShot(_ p: SidebarLayout.Priority) -> Bitmap? {
                fixturePriority(p)
                return Bitmap(view: rowHost(session, showsClose: false, width: 120))
            }
            if let narrowHigh = narrowShot(.high), let narrowBlank = narrowShot(.none) {
                check(
                    !narrowHigh.sameContent(as: narrowBlank),
                    "行窄到 120 点时，图标还在（让位的是标题，不是它）"
                )
            } else {
                check(false, "窄行摆得出来")
            }
            fixturePriority(.none)

            model.setSuspended(true, for: session.id)
            let legacy = Bitmap(view: rowHost(session, showsClose: false))
            model.setSuspended(false, for: session.id)
            let bare = Bitmap(view: rowHost(session, showsClose: false))
            if let legacy, let bare {
                check(!legacy.sameContent(as: bare), "挂起的标题弱化，恢复后回到普通层级")
            } else { check(false, "旧挂起对照行摆得出来") }

            for status in SidebarLayout.Status.allCases {
                model.setStatus(status, for: session.id)
                if let marked = Bitmap(view: rowHost(session, showsClose: false)), let bare {
                    check(!marked.sameContent(as: bare), "状态「\(status.label)」在 tab 上可见")
                } else { check(false, "状态行摆得出来") }
            }
            model.setStatus(nil, for: session.id)
            if let restored = Bitmap(view: rowHost(session, showsClose: false)), let bare {
                check(restored.sameContent(as: bare), "清除状态后行恢复原样")
            }

            func narrowStatusShot(_ status: SidebarLayout.Status?) -> Bitmap? {
                model.setStatus(status, for: session.id)
                let row = SessionRow(
                    bits: model.rowSnapshot(
                        Tree.Row(node: .session(session), depth: 0), in: model.activeWindow
                    ).session ?? .empty,
                    session: session, machineLabel: nil, model: model, favicons: model.favicons,
                    changeCount: 0, pendingCount: 0, expanded: false, showsClose: false,
                    toggleExpanded: {}, badgeBackdrop: AppTheme.sidebar
                )
                .padding(.horizontal, 7)
                .frame(width: 120, height: RowView.rowHeight)
                .background(AppTheme.sidebar)
                let host = NSHostingView(rootView: row)
                host.frame = NSRect(x: 0, y: 0, width: 120, height: RowView.rowHeight)
                host.layoutSubtreeIfNeeded()
                return Bitmap(view: host)
            }
            if let narrowOn = narrowStatusShot(.waiting), let narrowOff = narrowStatusShot(nil) {
                check(!narrowOn.sameContent(as: narrowOff), "行窄到 120 点时等待状态仍可见")
            } else { check(false, "窄行摆得出来") }
            model.setStatus(nil, for: session.id)

            //
            //
            let ladder = VStack(spacing: 0) {
                ForEach(SidebarLayout.Priority.allCases.reversed(), id: \.self) { p in
                    HStack(spacing: 8) {
                        Text("会话 \(p.label)")
                            .font(.system(size: 13)).foregroundStyle(AppTheme.text)
                        PriorityGlyph(priority: p)
                        Spacer()
                    }
                    .padding(.horizontal, 7)
                    .frame(width: 250, height: RowView.rowHeight)
                }
                ForEach([SidebarLayout.Priority.none, .high], id: \.self) { p in
                    HStack(spacing: 8) {
                        Text(p == .none ? "会话 挂起" : "会话 挂起+高")
                            .font(.system(size: 13)).foregroundStyle(AppTheme.text)
                        PriorityGlyph(priority: p)
                        SuspendGlyph(suspended: true)
                        Spacer()
                    }
                    .padding(.horizontal, 7)
                    .frame(width: 250, height: RowView.rowHeight)
                }
            }
            .background(AppTheme.sidebar)
            let ladderHost = NSHostingView(rootView: ladder)
            ladderHost.frame = NSRect(
                x: 0, y: 0, width: 250,
                height: RowView.rowHeight * CGFloat(SidebarLayout.Priority.allCases.count + 2)
            )
            ladderHost.layoutSubtreeIfNeeded()
            if let rep = ladderHost.bitmapImageRepForCachingDisplay(in: ladderHost.bounds) {
                ladderHost.cacheDisplay(in: ladderHost.bounds, to: rep)
                if let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: "/tmp/texo-priority.png"))
                    print("  （四档并排画在 /tmp/texo-priority.png）")
                }
            }
        } else {
            check(false, "造得出一条假会话")
        }

        //
        for (status, what, dominant) in [
            (FileChange.Status.added, "新增那行的 A 是绿的", "g"),
            (FileChange.Status.deleted, "删除那行的 D 是红的", "r"),
            (FileChange.Status.modified, "改过那行的 M 是橙的", "ro"),
            (FileChange.Status.committed, "自己提交了那行的 ✓ 是灰的", "gray"),
            (FileChange.Status.clean, "动过但没差异那行的 · 是灰的", "gray"),
            (FileChange.Status.unmanaged, "没有仓库管那行的 ? 是灰的", "gray"),
        ] {
            let row = ChangeRow(file: FileChange(path: "src/app.rs", status: status))
                .padding(.horizontal, 7)
                .frame(width: 250, height: RowView.rowHeight)
                .background(AppTheme.sidebar)
            let host = NSHostingView(rootView: row)
            host.frame = NSRect(x: 0, y: 0, width: 250, height: RowView.rowHeight)
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
                check(false, what, "画不出来")
                continue
            }
            host.cacheDisplay(in: host.bounds, to: rep)
            let scale = CGFloat(rep.pixelsWide) / host.bounds.width
            let cell = NSRect(
                x: 0, y: 0, width: 26 * scale, height: CGFloat(rep.pixelsHigh)
            )
            guard let color = mostSaturated(in: rep, rect: cell)?.usingColorSpace(.deviceRGB) else {
                check(false, what, "那一格里一个带颜色的像素都没有")
                continue
            }
            let (r, g, b) = (color.redComponent, color.greenComponent, color.blueComponent)
            let spread = max(r, g, b) - min(r, g, b)
            let passed = switch dominant {
            case "g": g > r && g > b
            case "r": r > g && r > b
            case "gray": spread < 0.1
            default: r > g && g > b // Orange has the most red and the least blue.
            }
            check(passed, what, String(format: "实测 rgb(%.2f, %.2f, %.2f)", r, g, b))
        }

        //
        do {
            // Only registered machines contribute a directory label.
            let remote = Remote(name: "core", host: "probe.invalid", auto: false, state: .down, socket: "/tmp/layout.sock")
            model.enqueueForProbe(.remoteChanged(remote), from: nil)
            model.flushEventsForProbe()
            func folderShot(_ bind: (inout SidebarLayout, String) -> Void) -> Bitmap? {
                var layout = SidebarLayout()
                let id = layout.addFolder(name: "项目")
                bind(&layout, id)
                guard let folder = layout.folder(id) else { return nil }
                let row = Tree.Row(node: .folder(folder, children: []), depth: 0)
                let snap = model.rowSnapshot(row, in: model.activeWindow)
                let view = SidebarNativeRowView(frame: NSRect(x: 0, y: 0, width: size.width,
                    height: SidebarNativeMetrics.height(for: snap)))
                view.configure(.row(snap), extras: SidebarRowExtras())
                return Bitmap(view: view)
            }

            let bare = folderShot { _, _ in }
            let remoteOnly = folderShot { layout, id in
                layout.setCwd("/workstation/proj", for: id, on: "core")
            }
            let localOnly = folderShot { layout, id in
                layout.setCwd("/Users/me/proj", for: id)
            }
            let both = folderShot { layout, id in
                layout.setCwd("/Users/me/proj", for: id)
                layout.setCwd("/workstation/proj", for: id, on: "core")
            }

            check(
                bare != nil && remoteOnly != nil && localOnly != nil && both != nil,
                "四种绑定状态的分组行都画得出来"
            )
            if let bare, let remoteOnly, let localOnly, let both {
                check(
                    !bare.sameContent(as: remoteOnly),
                    "只绑了远端目录时，行上也看得出来（以前这里和没绑一模一样）"
                )
                check(!bare.sameContent(as: localOnly), "绑了本机目录时行上看得出来")
                check(
                    !localOnly.sameContent(as: both),
                    "本机之外再绑一台远端，行上要多出那一条"
                )
            }
        }

        return ok
    }

    ///
    ///
    @MainActor
    private static func iconClusters(in shot: Bitmap, band: CGFloat) -> [(from: Int, to: Int)] {
        let background = shot.pixel(x: 2, y: shot.height / 2)
        let bottom = min(Int(band * shot.scale) - 2, shot.height - 1)
        guard bottom > 2 else { return [] }
        let maxGap = max(Int(4 * shot.scale), 1)

        var clusters: [(from: Int, to: Int)] = []
        var start: Int?
        var last = 0
        for x in 0 ..< shot.width {
            var inked = false
            for y in 2 ... bottom where shot.differs(x: x, y: y, from: background) {
                inked = true
                break
            }
            if inked {
                if start == nil { start = x }
                last = x
            } else if let from = start, x - last > maxGap {
                clusters.append((from, last))
                start = nil
            }
        }
        if let from = start { clusters.append((from, last)) }
        return clusters
    }

    private static func mostSaturated(in rep: NSBitmapImageRep, rect: NSRect) -> NSColor? {
        var best: NSColor?
        var bestSpread = -1.0
        for y in Int(rect.minY) ..< min(Int(rect.maxY), rep.pixelsHigh) {
            for x in Int(rect.minX) ..< min(Int(rect.maxX), rep.pixelsWide) {
                guard let color = rep.colorAt(x: x, y: y) else { continue }
                let spread = max(color.redComponent, color.greenComponent, color.blueComponent)
                    - min(color.redComponent, color.greenComponent, color.blueComponent)
                if spread > bestSpread {
                    bestSpread = spread
                    best = color
                }
            }
        }
        return best
    }
}

///
@MainActor
struct Bitmap {
    let rep: NSBitmapImageRep
    let width: Int
    let height: Int
    let scale: CGFloat

    init?(view: NSView) {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        self.rep = rep
        width = rep.pixelsWide
        height = rep.pixelsHigh
        scale = view.bounds.width > 0 ? CGFloat(rep.pixelsWide) / view.bounds.width : 1
    }

    func pixel(x: Int, y: Int) -> NSColor {
        rep.colorAt(x: x, y: y) ?? .black
    }

    ///
    func blocks(differingFrom reference: NSColor) -> [(from: Int, to: Int, top: Int, height: Int)] {
        var result: [(from: Int, to: Int, top: Int, height: Int)] = []
        for y in 0..<height {
            // colorAt/usingColorSpace create autoreleased Cocoa objects. Drain
            // each scanline rather than retaining a whole screenshot's colors.
            let run = autoreleasepool { longestRun(row: y, differingFrom: reference) }
            guard run.to > run.from else { continue }
            if var last = result.last,
               last.top + last.height == y,
               abs(last.from - run.from) <= 2, abs(last.to - run.to) <= 2 {
                last.height += 1
                result[result.count - 1] = last
            } else {
                result.append((run.from, run.to, y, 1))
            }
        }
        return result
    }

    ///
    func longestRun(row y: Int, differingFrom reference: NSColor) -> (from: Int, to: Int) {
        var best = (from: 0, to: -1)
        var start: Int?
        for x in 0..<width {
            let differs = distance(pixel(x: x, y: y), reference) > 0.02
            if differs, start == nil { start = x }
            if !differs || x == width - 1 {
                if let from = start {
                    let to = differs ? x : x - 1
                    if to - from > best.to - best.from { best = (from, to) }
                }
                start = nil
            }
        }
        return best
    }

    ///
    func lastRun(
        row y: Int, differingFrom reference: NSColor, before limit: Int? = nil
    ) -> (from: Int, to: Int) {
        var result = (from: 0, to: -1)
        var end: Int?
        let start = limit.map { $0 - 1 } ?? (width - 1)
        guard start >= 0 else { return result }
        for x in stride(from: start, through: 0, by: -1) {
            let differs = self.differs(x: x, y: y, from: reference)
            if differs, end == nil { end = x }
            if !differs, let to = end {
                result = (x + 1, to)
                break
            }
            if differs, x == 0, let to = end { result = (0, to) }
        }
        return result
    }

    func sameContent(as other: Bitmap) -> Bool {
        guard width == other.width, height == other.height else { return false }
        for y in stride(from: 0, to: height, by: 2) {
            let differs = autoreleasepool {
                stride(from: 0, to: width, by: 2).contains {
                    distance(pixel(x: $0, y: y), other.pixel(x: $0, y: y)) > 0.02
                }
            }
            if differs { return false }
        }
        return true
    }

    func runHeight(column x: Int, differingFrom reference: NSColor) -> Int {
        guard x >= 0, x < width else { return 0 }
        var best = 0
        var run = 0
        for y in 0..<height {
            if differs(x: x, y: y, from: reference) {
                run += 1
                best = max(best, run)
            } else {
                run = 0
            }
        }
        return best
    }

    func differs(x: Int, y: Int, from reference: NSColor) -> Bool {
        distance(pixel(x: x, y: y), reference) > 0.02
    }

    private func distance(_ a: NSColor, _ b: NSColor) -> CGFloat {
        guard let a = a.usingColorSpace(.sRGB), let b = b.usingColorSpace(.sRGB) else { return 0 }
        return abs(a.redComponent - b.redComponent)
            + abs(a.greenComponent - b.greenComponent)
            + abs(a.blueComponent - b.blueComponent)
    }
}
