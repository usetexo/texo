import AppKit
import TexoCore
import Foundation
import SwiftUI

///
/// ```sh
/// TEXO_PROBE=favicon app/.build/debug/Context
/// ```
///
///
///
///
enum FaviconProbe {
    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }

        let home = ProbeSupport.claimProbeRoot()
        defer { ProbeSupport.releaseProbeRoot(home) }

        guard let page = writeProbeSite() else {
            print("✗ 写不出探针站点")
            return false
        }
        defer { try? FileManager.default.removeItem(at: page.deletingLastPathComponent()) }

        let icon32 = FaviconCandidate(href: "https://a/32.png", rel: "icon", sizes: "32x32", type: "")
        let touch = FaviconCandidate(
            href: "https://a/touch.png", rel: "apple-touch-icon", sizes: "180x180", type: ""
        )
        let huge = FaviconCandidate(href: "https://a/512.png", rel: "icon", sizes: "512x512", type: "")
        check(
            FaviconStore.best(of: [touch, icon32], page: "https://a/x") == icon32.href,
            "有正经 favicon 时不选 apple-touch-icon"
        )
        check(
            FaviconStore.best(of: [huge, icon32], page: "https://a/x") == icon32.href,
            "多个尺寸里挑最接近 32 像素的那一个"
        )
        check(
            FaviconStore.best(of: [], page: "https://a:8443/deep/page?q=1")
                == "https://a:8443/favicon.ico",
            "没有候选时按 <origin>/favicon.ico 兜一手，端口要带上",
            FaviconStore.best(of: [], page: "https://a:8443/deep/page?q=1") ?? "nil"
        )
        check(
            FaviconStore.best(of: [], page: "file:///tmp/x.html") == nil,
            "本地文件没有 /favicon.ico 这个约定，不去瞎试"
        )
        check(
            FaviconStore.siteKey(forPage: "https://x.dev/a")
                == FaviconStore.siteKey(forPage: "https://x.dev/b"),
            "同一个站点的两页共用站点那一级的缓存"
        )
        check(
            FaviconStore.siteKey(forPage: "http://localhost:3000/")
                != FaviconStore.siteKey(forPage: "http://localhost:8080/"),
            "端口不同算两个站点"
        )
        check(
            FaviconStore.sessionKey("abc123") != FaviconStore.sessionKey("abc124"),
            "两个 tab 各有各的 key"
        )
        check(
            FaviconStore.sessionKey("x.dev") != FaviconStore.siteKey(forPage: "https://x.dev/"),
            "会话 key 撞不到同名的站点 key 上",
            "\(FaviconStore.sessionKey("x.dev"))"
        )
        check(
            !FaviconStore.sessionKey("build.host/abc123").contains("/"),
            "远端会话 id 里的斜杠不会跑进文件名",
            FaviconStore.sessionKey("build.host/abc123")
        )
        check(
            FaviconStore.isRoot(page: "https://x.dev/?q=1")
                && FaviconStore.isRoot(page: "https://x.dev")
                && !FaviconStore.isRoot(page: "https://x.dev/docx/a"),
            "根页面认得出来，query 和末尾斜杠不影响"
        )

        let store = FaviconStore()
        let pane = WebPane(sessionID: "favicon-probe", url: page.absoluteString)
        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 900, height: 600),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = pane.chromiumView
        window.makeKeyAndOrderFront(nil)

        var reported: [[FaviconCandidate]] = []
        pane.onFaviconCandidates = { candidates, reportedPage in
            reported.append(candidates)
            store.discover(candidates, page: reportedPage, session: pane.sessionID)
        }
        pane.start()

        guard let key = FaviconStore.siteKey(forPage: page.absoluteString) else {
            print("✗ 算不出探针页面的缓存 key")
            return false
        }
        wait(until: { store.icon(forSession: pane.sessionID, page: page.absoluteString) != nil }, seconds: 15)

        check(
            reported.first?.contains { $0.href.hasSuffix("icon.png") } == true,
            "页面里的 <link rel=icon> 过了桥",
            "收到的是 \(reported)"
        )
        let icon = store.icon(forSession: pane.sessionID, page: page.absoluteString)
        check(icon != nil, "图标取到了、解出来了，摆在能画的地方", "15 秒还没到")
        if let icon {
            check(
                icon.image.size == NSSize(width: 16, height: 16),
                "统一成 16 点见方", "size=\(icon.image.size)"
            )
            check(
                (icon.image.representations.first?.pixelsWide ?? 0) == 32,
                "像素是 32×32 —— retina 上不糊",
                "pixelsWide=\(icon.image.representations.first?.pixelsWide ?? 0)"
            )
        }
        let cached = home.appendingPathComponent("favicons/\(key).png")
        check(
            FileManager.default.fileExists(atPath: cached.path),
            "落在了 $TEXO_HOME/favicons 下", cached.path
        )

        let reopened = FaviconStore()
        check(
            reopened.icon(forSession: pane.sessionID, page: page.absoluteString) == nil,
            "新开的 store 一开始是空的（读盘发生在 prefetch，不在 body 里）"
        )
        reopened.prefetch(sessions: [(id: pane.sessionID, url: page.absoluteString)])
        check(
            reopened.icon(forSession: pane.sessionID, page: page.absoluteString) != nil,
            "重开 app 之后，不建任何 webview 也认得出这个站点的图标"
        )

        reported.removeAll()
        pane.chromiumView?.evaluateJavaScript(
            "document.querySelector('link[rel=icon]').href = 'icon2.png';"
        )
        wait(until: { reported.contains { $0.contains { $0.href.hasSuffix("icon2.png") } } }, seconds: 5)
        check(
            reported.contains { $0.contains { $0.href.hasSuffix("icon2.png") } },
            "页面在原地换掉图标（单页应用那种）也报得出来",
            "收到的是 \(reported)"
        )

        //
        if let dark = (try? Data(contentsOf: page.deletingLastPathComponent()
            .appendingPathComponent("dark.png"))).flatMap(FaviconStore.decode)
        {
            let brightest = render(SessionIcon(
                program: "", kind: .web(url: "https://dark.example", profile: nil), favicon: dark
            ), pick: { max($0, $1, $2) })
            let peak = brightest.map { max($0.red, $0.green, $0.blue) } ?? 1
            check(
                peak < 0.35,
                "深色图标就那么画着，没有衬底也没有描边",
                "最亮的一点 = \(peak)（亮起来就是又垫上了什么）"
            )
        } else {
            check(false, "读得到探针用的深色图标")
        }
        check(FaviconStore.decode(Data("not an image".utf8)) == nil, "解不出来的东西不当图标")

        check(icon?.isFilledSquare == true, "铺满整张的图标认得出是实心方块")
        if let dot = try? Data(contentsOf: page.deletingLastPathComponent()
            .appendingPathComponent("dot.png"))
        {
            check(
                FaviconStore.decode(dot)?.isFilledSquare == false,
                "中间一颗、四周透明的 logo 型图标不算方块（切了也看不出，别白切）"
            )
        } else {
            check(false, "读得到探针用的透明底图标")
        }
        if let icon {
            let square = FaviconStore.Icon(
                image: icon.image, isFilledSquare: true
            )
            let raw = FaviconStore.Icon(
                image: icon.image, isFilledSquare: false
            )
            let clipped = countColored(square)
            let full = countColored(raw)
            check(
                clipped < full,
                "满幅方块的四个角真的被切掉了",
                "切过 \(clipped) 像素，没切 \(full) 像素"
            )
            check(
                Double(clipped) > Double(full) * 0.82,
                "切的是圆角，不是切成一个圆片",
                "切过 \(clipped) / 没切 \(full)"
            )
        }

        if let icon {
            let drawn = render(SessionIcon(
                program: "", kind: .web(url: page.absoluteString, profile: nil), favicon: icon
            ))
            let plain = render(SessionIcon(program: "", kind: .web(url: "", profile: nil), favicon: nil))
            check(
                drawn.map { $0.red - $0.blue > 0.25 } == true,
                "侧边栏那一行画的是站点图标，不是地球仪",
                "采到 \(drawn.map { "r=\($0.red) g=\($0.green) b=\($0.blue)" } ?? "nil")"
            )
            check(
                plain.map { abs($0.red - $0.blue) < 0.08 } == true,
                "没取到图标时仍然画那个灰地球仪",
                "采到 \(plain.map { "r=\($0.red) g=\($0.green) b=\($0.blue)" } ?? "nil")"
            )
            let nativeDrawn = renderNative(url: page.absoluteString, favicon: icon)
            let nativePlain = renderNative(url: page.absoluteString, favicon: nil)
            check(
                nativeDrawn.map { $0.red - $0.blue > 0.25 } == true,
                "AppKit 侧栏行画的是站点图标，不是地球仪",
                "采到 \(nativeDrawn.map { "r=\($0.red) g=\($0.green) b=\($0.blue)" } ?? "nil")"
            )
            check(
                nativePlain.map { abs($0.red - $0.blue) < 0.12 } == true,
                "AppKit 侧栏行没取到图标时画灰地球仪",
                "采到 \(nativePlain.map { "r=\($0.red) g=\($0.green) b=\($0.blue)" } ?? "nil")"
            )
        }

        if let icon, let dark = (try? Data(contentsOf: page.deletingLastPathComponent()
            .appendingPathComponent("dark.png"))).flatMap(FaviconStore.decode),
            let dot = (try? Data(contentsOf: page.deletingLastPathComponent()
                .appendingPathComponent("dot.png"))).flatMap(FaviconStore.decode)
        {
            writePreview(icons: [icon, dot, dark])
        }

        ok = checkPerTabIcons(window: window, home: home, check: check) && ok
        ok = checkRealSites(window: window, check: check) && ok
        return ok
    }

    ///
    ///
    @MainActor
    private static func checkPerTabIcons(
        window: NSWindow, home: URL, check: (Bool, String, @autoclosure () -> String) -> Void
    ) -> Bool {
        guard let dir = writeMultiIconSite() else {
            check(false, "写得出一个「一个站点两种图标」的探针站点", "")
            return false
        }
        defer { try? FileManager.default.removeItem(at: dir) }
        let redPage = dir.appendingPathComponent("red.html").absoluteString
        let bluePage = dir.appendingPathComponent("blue.html").absoluteString
        let barePage = dir.appendingPathComponent("bare.html").absoluteString

        let store = FaviconStore()
        var ok = true
        func hue(_ tab: String, _ url: String, in store: FaviconStore) -> String {
            guard let rgb = center(store.icon(forSession: tab, page: url)) else { return "没图标" }
            if rgb.red > 0.5, rgb.blue < 0.3 { return "红" }
            if rgb.blue > 0.5, rgb.red < 0.3 { return "蓝" }
            return "r=\(rgb.red) g=\(rgb.green) b=\(rgb.blue)"
        }
        func expect(
            _ tab: String, _ url: String, _ want: String, _ what: String, in store: FaviconStore
        ) {
            let got = hue(tab, url, in: store)
            check(got == want, what, "画的是「\(got)」，要的是「\(want)」")
            ok = ok && got == want
        }
        //
        func open(tab: String, at url: String, until want: String) {
            let pane = WebPane(sessionID: tab, url: url)
            window.contentView = pane.chromiumView
            pane.onFaviconCandidates = { store.discover($0, page: $1, session: tab) }
            pane.start()
            wait(until: { hue(tab, url, in: store) == want }, seconds: 15)
        }

        open(tab: "tab-red", at: redPage, until: "红")
        open(tab: "tab-blue", at: bluePage, until: "蓝")

        expect("tab-blue", bluePage, "蓝", "后报的那个 tab 拿到自己的图标", in: store)
        expect("tab-red", redPage, "红", "先报的那个 tab 不受影响，图标没被后一个顶掉", in: store)
        expect(
            "tab-bare", barePage, "红",
            "没报过图标的 tab 退回站点那一级（第一个报上来的那张）", in: store
        )

        open(tab: "tab-red", at: bluePage, until: "蓝")
        expect("tab-red", bluePage, "蓝", "同一个 tab 换到另一个应用，自己的图标跟着换", in: store)
        expect("tab-blue", bluePage, "蓝", "它换页不牵动别的 tab", in: store)
        expect("tab-bare", barePage, "红", "站点那颗种子没被路过的导航改写", in: store)

        let favicons = home.appendingPathComponent("favicons")
        let exists = { (key: String?) in
            key.map { FileManager.default.fileExists(
                atPath: favicons.appendingPathComponent("\($0).png").path
            ) } ?? false
        }
        check(
            exists(FaviconStore.siteKey(forPage: redPage)),
            "站点那一级（种子）落了盘", favicons.path
        )
        check(
            exists(FaviconStore.sessionKey("tab-blue")) && exists(FaviconStore.sessionKey("tab-red")),
            "两个 tab 各自落了一份 —— 重开 app 时侧边栏只有磁盘这一个来源", ""
        )
        check(
            !exists(FaviconStore.sessionKey("tab-bare")),
            "没报过图标的 tab 不占文件", ""
        )

        let reopened = FaviconStore()
        reopened.prefetch(sessions: [
            (id: "tab-red", url: bluePage), (id: "tab-blue", url: bluePage),
            (id: "tab-bare", url: barePage),
        ])
        expect("tab-blue", bluePage, "蓝", "重开 app 后，那个 tab 还是自己的图标", in: reopened)
        expect("tab-red", bluePage, "蓝", "重开 app 后，换过页的 tab 记的是换之后那张", in: reopened)
        expect("tab-bare", barePage, "红", "重开 app 后，没图标的 tab 照样退回站点那一级", in: reopened)
        return ok
    }

    private static func center(_ icon: FaviconStore.Icon?) -> (red: Double, green: Double, blue: Double)? {
        guard let rep = icon?.image.representations.first as? NSBitmapImageRep,
              let color = rep.colorAt(x: rep.pixelsWide / 2, y: rep.pixelsHigh / 2)
        else { return nil }
        return (
            red: Double(color.redComponent),
            green: Double(color.greenComponent),
            blue: Double(color.blueComponent)
        )
    }

    private static func writeMultiIconSite() -> URL? {
        let dir = ProbeSupport.probeScratch("favicon-paths")
        func writePage(_ name: String, icon: String?) -> Bool {
            let link = icon.map { "<link rel=\"icon\" sizes=\"32x32\" href=\"\($0)\">" } ?? ""
            return (try? """
                <meta charset=utf-8><title>\(name)</title>\(link)<h1>\(name)</h1>
                """.write(
                to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8
            )) != nil
        }
        guard (try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true
        )) != nil,
            writePNG(to: dir.appendingPathComponent("red.png"), color: .systemRed),
            writePNG(to: dir.appendingPathComponent("blue.png"), color: .systemBlue),
            writePage("red.html", icon: "red.png"),
            writePage("blue.html", icon: "blue.png"),
            writePage("bare.html", icon: nil)
        else { return nil }
        return dir
    }

    ///
    @MainActor
    private static func writePreview(icons: [FaviconStore.Icon]) {
        let row = HStack(spacing: 6) {
            ForEach(Array(icons.enumerated()), id: \.offset) { item in
                SessionIcon(program: "", kind: .web(url: "https://x", profile: nil), favicon: item.element)
            }
            SessionIcon(program: "", kind: .web(url: "", profile: nil), favicon: nil)
            SessionIcon(program: "claude", kind: .terminal(command: [], cwd: "", env: [], login: false), favicon: nil)
            SessionIcon(program: "codex", kind: .terminal(command: [], cwd: "", env: [], login: false), favicon: nil)
            SessionIcon(program: "deepseek", kind: .agentStream(command: [], cwd: "", env: [], login: true), favicon: nil)
        }
        .padding(6)
        .background(AppTheme.sidebar)

        let hosting = NSHostingView(rootView: row)
        hosting.frame = NSRect(origin: .zero, size: hosting.fittingSize)
        let window = NSWindow(
            contentRect: hosting.frame, styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.3))

        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        let zoom = 8
        guard let big = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: rep.pixelsWide * zoom, pixelsHigh: rep.pixelsHigh * zoom,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: rep.pixelsWide * zoom * 4, bitsPerPixel: 32
        ) else { return }
        big.size = NSSize(width: big.pixelsWide, height: big.pixelsHigh)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: big)
        NSGraphicsContext.current?.imageInterpolation = .none
        rep.draw(in: NSRect(x: 0, y: 0, width: big.pixelsWide, height: big.pixelsHigh))
        NSGraphicsContext.restoreGraphicsState()
        guard let png = big.representation(using: .png, properties: [:]) else { return }
        let url = URL(fileURLWithPath: "/tmp/texo-favicon.png")
        try? png.write(to: url)
        print("  （满幅方块 / 透明底 logo / 纯深色 / 地球仪 / claude / codex 画在 \(url.path)）")
    }

    ///
    @MainActor
    private static func render(
        _ icon: SessionIcon,
        pick: (Double, Double, Double) -> Double = { max($0, $1, $2) - min($0, $1, $2) }
    ) -> (red: Double, green: Double, blue: Double)? {
        guard let rep = renderRep(icon) else { return nil }
        var best: (red: Double, green: Double, blue: Double)?
        var bestScore = -1.0
        forEachPixel(rep) { r, g, b in
            let score = pick(r, g, b)
            if score > bestScore {
                bestScore = score
                best = (red: r, green: g, blue: b)
            }
        }
        return best
    }

    ///
    @MainActor
    private static func countColored(_ icon: FaviconStore.Icon) -> Int {
        guard let rep = renderRep(SessionIcon(
            program: "", kind: .web(url: "https://shape.example", profile: nil), favicon: icon
        )) else { return 0 }
        var count = 0
        forEachPixel(rep) { r, g, b in
            if max(r, g, b) - min(r, g, b) > 0.2 { count += 1 }
        }
        return count
    }


    @MainActor
    private static func forEachPixel(
        _ rep: NSBitmapImageRep, _ body: (Double, Double, Double) -> Void
    ) {
        for y in 0 ..< rep.pixelsHigh {
            for x in 0 ..< rep.pixelsWide {
                guard let color = rep.colorAt(x: x, y: y) else { continue }
                body(
                    Double(color.redComponent),
                    Double(color.greenComponent),
                    Double(color.blueComponent)
                )
            }
        }
    }

    @MainActor
    private static func renderNative(
        url: String,
        favicon: FaviconStore.Icon?,
        pick: (Double, Double, Double) -> Double = { max($0, $1, $2) - min($0, $1, $2) }
    ) -> (red: Double, green: Double, blue: Double)? {
        guard let session = ProbeSupport.fakeSession(
            id: "favicon-native-probe",
            socket: "/tmp/texo-favicon-native.sock",
            pid: 0,
            kind: .webPage(url)
        ) else { return nil }
        let row = SidebarNativeRowView(frame: NSRect(x: 0, y: 0, width: 260, height: SidebarNativeMetrics.row))
        row.appearance = NSAppearance(named: .darkAqua)
        let snapshot = SidebarRowSnapshot(
            row: Tree.Row(node: .session(session), depth: 0),
            note: "",
            showsOpenedChange: false,
            selected: false,
            changeCount: 0,
            pendingCount: 0,
            expanded: false,
            inRightColumn: false,
            session: .empty,
            machineLabel: nil,
            folder: nil
        )
        var extras = SidebarRowExtras()
        extras.favicon = favicon
        row.configure(.row(snapshot), extras: extras)
        guard let rep = row.bitmapImageRepForCachingDisplay(in: row.bounds) else { return nil }
        row.cacheDisplay(in: row.bounds, to: rep)
        let scale = CGFloat(rep.pixelsWide) / max(1, row.bounds.width)
        let iconRect = CGRect(
            x: SidebarNativeMetrics.inset + SidebarNativeMetrics.lead,
            y: SidebarNativeMetrics.row / 2 - 8,
            width: 16,
            height: 16
        )
        var best: (red: Double, green: Double, blue: Double)?
        var bestScore = -1.0
        for py in Int(iconRect.minY * scale)..<Int(iconRect.maxY * scale) {
            for px in Int(iconRect.minX * scale)..<Int(iconRect.maxX * scale) {
                guard let color = rep.colorAt(x: px, y: py)?.usingColorSpace(.sRGB),
                      color.alphaComponent > 0.1 else { continue }
                let r = Double(color.redComponent), g = Double(color.greenComponent), b = Double(color.blueComponent)
                let score = pick(r, g, b)
                if score > bestScore {
                    bestScore = score
                    best = (red: r, green: g, blue: b)
                }
            }
        }
        return best
    }

    @MainActor
    private static func renderRep(_ icon: SessionIcon) -> NSBitmapImageRep? {
        let hosting = NSHostingView(rootView: icon.frame(width: 16, height: 16).background(
            AppTheme.sidebar
        ))
        hosting.frame = NSRect(x: 0, y: 0, width: 16, height: 16)
        let window = NSWindow(
            contentRect: hosting.frame, styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.3))

        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
            return nil
        }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        return rep
    }

    ///
    /// ```sh
    /// TEXO_PROBE=favicon TEXO_PROBE_FAVICON_URLS=https://github.com,https://news.ycombinator.com \
    ///   app/.build/debug/Context
    /// ```
    ///
    ///
    @MainActor
    private static func checkRealSites(
        window: NSWindow, check: (Bool, String, @autoclosure () -> String) -> Void
    ) -> Bool {
        guard let raw = ProcessInfo.processInfo.environment["TEXO_PROBE_FAVICON_URLS"],
              !raw.isEmpty
        else { return true }

        var ok = true
        let store = FaviconStore()
        for url in raw.split(separator: ",").map(String.init) {
            let pane = WebPane(sessionID: "favicon-real-\(url)", url: url)
            window.contentView = pane.chromiumView
            pane.onFaviconCandidates = { store.discover($0, page: $1, session: pane.sessionID) }
            pane.start()
            wait(until: { store.icon(forSession: pane.sessionID, page: pane.currentURL) != nil }, seconds: 25)
            let icon = store.icon(forSession: pane.sessionID, page: pane.currentURL)
            check(
                icon != nil, "真站点的图标取得到：\(url)",
                "停在 \(pane.currentURL)，25 秒没等到"
            )
            if let icon {
                print("  \(url) → \(icon.isFilledSquare ? "满幅方块，切圆角" : "透明底 logo，不切")")
            }
            ok = ok && icon != nil
        }
        return ok
    }

    @MainActor
    private static func wait(until done: () -> Bool, seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline, !done() {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
    }

    private static func writeProbeSite() -> URL? {
        let dir = ProbeSupport.probeScratch("favicon-site")
        let page = dir.appendingPathComponent("index.html")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try """
                <meta charset=utf-8><title>图标探针</title>
                <link rel="icon" sizes="32x32" href="icon.png">
                <h1>hi</h1>
                """.write(to: page, atomically: true, encoding: .utf8)
        } catch {
            return nil
        }
        guard writePNG(to: dir.appendingPathComponent("icon.png"), color: .systemOrange),
              writePNG(to: dir.appendingPathComponent("icon2.png"), color: .systemTeal),
              writePNG(
                  to: dir.appendingPathComponent("dark.png"),
                  color: NSColor(white: 0.04, alpha: 1)
              ),
              writePNG(
                  to: dir.appendingPathComponent("dot.png"),
                  color: .systemOrange, inset: 8
              )
        else { return nil }
        return page
    }

    private static func writePNG(to url: URL, color: NSColor, inset: CGFloat = 0) -> Bool {
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 32,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 32 * 4, bitsPerPixel: 32
        ) else { return false }
        rep.size = NSSize(width: 32, height: 32)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        color.setFill()
        NSRect(x: inset, y: inset, width: 32 - inset * 2, height: 32 - inset * 2).fill()
        NSGraphicsContext.restoreGraphicsState()
        guard let png = rep.representation(using: .png, properties: [:]) else { return false }
        return (try? png.write(to: url)) != nil
    }
}
