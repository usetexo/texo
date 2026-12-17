import AppKit
import TexoCore
import CoreText
import Foundation
import SwiftUI

/// Opt-in whole production-root rendering, with public synthetic data and no
/// broker/model requests. Never order, activate, or make a window key/main.
enum NativeVisualProbe {
    private final class Window: ProbeSupport.OffscreenWindow {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }
    private final class Wire: AgentPanelConnection, @unchecked Sendable {
        func send(_ object: [String: Any]) throws { throw NSError(domain: "VisualFixtureReadOnly", code: 1) }
        func detach() {}
    }
    @MainActor static func run() -> Bool {
        let env = ProcessInfo.processInfo.environment
        guard let output = env["TEXO_VISUAL_OUTPUT"], let home = env["TEXO_HOME"],
              home == output + "/.texo-probe-home",
              let seed = WorkspacesStore.load(from: URL(fileURLWithPath: home + "/workspaces.json")),
              seed.list.count == 1, seed.currentID == "visual-seed", seed.current.members.isEmpty,
              seed.current.layout.folders.isEmpty, let data = try? Data(contentsOf: URL(fileURLWithPath: output + "/fixture.json")),
              let f = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = f["rows"] as? [[String: Any]], let scenes = f["scenes"] as? [String: [[String: Any]]] else { print("FAIL isolated visual fixture missing"); return false }
        NSApplication.shared.setActivationPolicy(.prohibited)
        var sessions: [Session] = []
        for (i, row) in rows.enumerated() {
            let program = row["program"] as? String
            let command = ["texo", row["sub"] as? String ?? "visual"]
            let kind: ProbeSupport.FakeKind = row["kind"] as? String == "file" ? .file
                : row["kind"] as? String == "terminal" ? (program == "codex" ? .codex : .terminal)
                : .agentStream(command: command, cwd: "/workspace/visual")
            guard let id = row["session"] as? String, let name = row["name"] as? String,
                  let raw = ProbeSupport.fakeSession(id: id, socket: home + "/unused-\(id).sock", pid: 0,
                    kind: kind,
                    title: name, state: row["state"] as? String ?? "idle", createdAt: UInt64(i),
                    code: id == "failed" ? 1 : 0,
                    agent: (row["program"] as? String).map { (tool:$0, cwd:row["cwd"] as? String ?? "/workspace/visual") }) else { return false }
            let machine = row["machine"] as? String ?? "local"
            let session = machine == "local" ? raw : raw.tagged(origin: RemoteOrigin(name: machine, socket: home + "/unused-remote.sock"))
            sessions.append(session)
        }
        guard let sharedLayout = f["layout"],
              let layoutData = try? JSONSerialization.data(withJSONObject:sharedLayout),
              let workspaces = try? JSONDecoder().decode(Workspaces.self,from:layoutData),
              workspaces.current.members == Set(sessions.map(\.id)) else {
            print("FAIL native/Web shared layout does not match sessions"); return false
        }
        guard WorkspacesStore.save(workspaces) else { return false }
        // Both clients consume the same manual LayoutSnapshot order.
        _ = SidebarViewStateStore.save(SidebarViewState(sorts:["visual-w":.manual]))
        let remoteCache = RemoteSessionDirectory()
        for origin in Set(sessions.compactMap { $0.origin?.name }).map({ RemoteOrigin(name: $0, socket: home + "/unused-remote.sock") }) {
            guard (try? remoteCache.reset(origin, sessions: sessions.filter { $0.origin?.name == origin.name && !$0.archived })) != nil else { return false }
        }
        guard remoteCache.save() else { return false }
        let model = WorkspaceModel()
        model.ingestForProbe(sessions)
        var frames: [[String: Any]] = []
        for (width, height) in [(1200,800),(900,560)] {
          for scene in ["overview", "approval", "long-approval"] {
            let stream = AgentStreamModel(probeSessionID: "visual", agentTool: "visual", connection: Wire())
            model.paneCoordinator.agents["visual"] = stream
            model.select(DragPayload.session("visual").text, in: model.activeWindow)
            var sequence = 0
            func feed(_ value: [String: Any]) {
                var event = value; sequence += 1; event["seq"] = sequence
                stream.ingestForProbe(String(decoding: try! JSONSerialization.data(withJSONObject: event), as: UTF8.self))
            }
            guard let events = scenes[scene] else { return false }
            for event in events { feed(event) }
            let host = NSHostingView(rootView: RootView(model: model).preferredColorScheme(Probe.shotScheme))
            host.frame = NSRect(x: 0, y: 0, width: width, height: height)
            let window = Window(contentRect: host.frame.offsetBy(dx: -10000, dy: -10000), styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            defer { window.contentView = nil }
            func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
            host.layoutSubtreeIfNeeded(); ProbeSupport.settle(0.3)
            let split = descendants(host).compactMap { $0 as? NSSplitView }.first { $0.isVertical && $0.arrangedSubviews.count >= 2 }
            split?.setPosition(250, ofDividerAt: 0)
            host.layoutSubtreeIfNeeded(); ProbeSupport.settle(0.3)
            if env["TEXO_VISUAL_TOOL_PROFILE"] == "1" {
                guard scene == "overview", let expected = f["expandedToolProfile"] as? [String: Any] else {
                    print("FAIL explicit native tool profile fixture missing"); return false
                }
                return NativeToolExpansionProbe.run(host: host, window: window, stream: stream,
                    expected: expected, output: output,
                    sourceIsCurrent: { model.paneCoordinator.agents["visual"] === stream })
            }
            // Hidden windows do not receive a visible live-resize cycle. Flush
            // the existing table coordinator, without replacing its row views.
            var sidebarGeometry: [[String: Any]] = []
            for table in descendants(host).compactMap({ $0 as? NSTableView }) {
                guard let coordinator = table.delegate as? NativeSidebarList.Coordinator else { continue }
                sidebarGeometry.append(["beforeWidth":coordinator.width,"clipWidth":coordinator.scroll.contentView.bounds.width,
                    "configuredWidths":coordinator.cells.values.map(\.configuredWidth),
                    "entries": (0..<table.numberOfRows).map { ["id":coordinator.id(at:$0), "height":table.rect(ofRow:$0).height] as [String:Any] }])
                coordinator.resize()
                for (id, cell) in coordinator.cells {
                    if let index = coordinator.index(of: id) { coordinator.configure(cell, row: index, force: true) }
                }
                table.layoutSubtreeIfNeeded()
                sidebarGeometry.append(["afterWidth":coordinator.width,"configuredWidths":coordinator.cells.values.map(\.configuredWidth)])
            }
            func capture(_ scene: String) -> Bool {
                host.layoutSubtreeIfNeeded(); ProbeSupport.settle(0.5); host.layoutSubtreeIfNeeded()
                // Selection anchoring may scroll a hidden table before the first
                // capture. Fixture viewport starts at the top on both clients.
                for table in descendants(host).compactMap({ $0 as? NSTableView }) {
                    guard let coordinator = table.delegate as? NativeSidebarList.Coordinator else { continue }
                    let before = coordinator.scroll.contentView.bounds.origin
                    coordinator.scroll.contentView.scroll(to: .zero)
                    coordinator.scroll.reflectScrolledClipView(coordinator.scroll.contentView)
                    sidebarGeometry.append(["scrollBefore":NSStringFromPoint(before),"scrollAfter":NSStringFromPoint(coordinator.scroll.contentView.bounds.origin)])
                }
                host.layoutSubtreeIfNeeded()
                guard !window.isVisible, !window.isKeyWindow, !window.isMainWindow,
                      model.paneCoordinator.agents["visual"] === stream,
                      let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width * 2, pixelsHigh: height * 2,
                          bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return false }
                bitmap.size = NSSize(width: width, height: height)
                host.cacheDisplay(in: host.bounds, to: bitmap)
                guard let png = bitmap.representation(using: .png, properties: [:]) else { return false }
                let name = "\(scene)-\(width)"
                do { try png.write(to: URL(fileURLWithPath: output + "/" + name + ".png")) } catch { return false }
                frames.append(["name":name,"width":width,"height":height,"scale":2,"sidebarWidth":split?.arrangedSubviews.first?.frame.width ?? -1,"windowVisible":window.isVisible,"windowKey":window.isKeyWindow,"nativePixelAccepted":false,"sidebarGeometry":sidebarGeometry])
                return true
            }
            guard capture(scene) else { return false }
            let fonts = descendants(host).compactMap { $0 as? NSTextView }.compactMap { $0.textStorage }.map { storage -> [String:Any] in
                let line = CTLineCreateWithAttributedString(storage)
                let runs = CTLineGetGlyphRuns(line) as! [CTRun]
                return ["text":storage.string, "runs":runs.map { run -> [String:Any] in
                    let attributes = CTRunGetAttributes(run) as NSDictionary
                    let font = attributes[kCTFontAttributeName] as! CTFont
                    return ["font":CTFontCopyPostScriptName(font) as String,"size":CTFontGetSize(font),"glyphs":CTRunGetGlyphCount(run)]
                }]
            }
            try? JSONSerialization.data(withJSONObject: fonts, options: [.prettyPrinted,.sortedKeys]).write(to: URL(fileURLWithPath: output + "/fonts-\(scene)-\(width).json"))
            if scene == "overview" {
                let tree = descendants(host).map { ["class":String(describing: type(of: $0)),"frame":NSStringFromRect($0.frame),"id":($0.accessibilityIdentifier() as String?) ?? ""] }
                try? JSONSerialization.data(withJSONObject: tree, options: [.prettyPrinted,.sortedKeys]).write(to: URL(fileURLWithPath: output + "/views-\(width).json"))
            }
          }
        }
        let appIcons = ["com.openai.codex", "com.anthropic.claudefordesktop", "ai.opencode.desktop"].map { id -> [String:Any] in
            ["bundleIdentifier":id, "path": NSWorkspace.shared.urlForApplication(withBundleIdentifier:id)?.path ?? NSNull()]
        }
        let manifest: [String: Any] = ["kind":"production-native-root-offscreen", "frames":frames,
            "os":ProcessInfo.processInfo.operatingSystemVersionString, "font":NSFont.systemFont(ofSize: 14).fontName, "locale":Locale.current.identifier,"collationLocale":Locale.current.collatorIdentifier ?? "","sharedLayout":f["layout"]!,
            "folderCount":model.layout.folders.count, "installedApps": appIcons,
            "programForms": sessions.map { ["id":$0.id,"program":$0.brandProgram,"kind":String(describing:$0.kind)] },
            "projectedRows":Tree.rows(Tree.build(layout:model.layout, sessions:sessions, sort:.manual)).map { ["id":$0.id,"depth":$0.depth] as [String:Any] },
            "scenes":scenes,
            "tagOrder":rows.filter { $0["tags"] != nil }.map { ["session":$0["session"]!,"tags":($0["tags"] as! [String]).sorted { $0.localizedStandardCompare($1) == .orderedAscending }] },
            "knownFixtureDifferences":["hidden native table explicitly flushed after split resize and scroll origin fixed at zero; visible lifecycle untested", "native exposes active filter search", "native clock not frozen", "native sidebar width recorded from render; default split may differ", "native system window traffic lights absent in borderless capture"],
            "visiblePresentationTested":false, "physicalInputTested":false, "nativePixelAccepted":false]
        do { try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: output + "/native-root-manifest.json")) }
        catch { return false }
        print("PASS production root captured without visible/key/main windows; fixture differences remain")
        return true
    }
}
