import AppKit
import SwiftUI
import TexoCore

///
///
///
@MainActor
enum UIGallery {
    struct Scene {
        let id: String
        let area: String
        let title: String
        let shoot: @MainActor (Shooter) -> Void
    }

    struct Entry: Encodable {
        let id: String
        let area: String
        let title: String
        let file: String
        let width: Int
        let height: Int
        var diff: Double?
    }

    final class Wire: AgentPanelConnection, @unchecked Sendable {
        func send(_ object: [String: Any]) throws {}
        func detach() {}
    }

    final class Column: NSView {
        override var isFlipped: Bool { true }
        var fill: NSColor = SidebarInk.sidebar
        override func draw(_ dirtyRect: NSRect) {
            fill.setFill()
            bounds.fill()
        }
    }

    @MainActor final class Shooter {
        let out: URL
        let theme: String
        let baseline: URL?
        var entries: [Entry] = []
        var failures: [String] = []
        private var scene: Scene?

        init(out: URL, theme: String, baseline: URL?) {
            self.out = out
            self.theme = theme
            self.baseline = baseline
        }

        func begin(_ scene: Scene) { self.scene = scene }

        func present(_ view: NSView, size: NSSize, title: String? = nil) -> NSWindow {
            let window: NSWindow
            if let title {
                window = ToolWindow.make(title: title, size: size, minSize: size)
            } else {
                window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                                  backing: .buffered, defer: false)
            }
            window.isReleasedWhenClosed = false
            window.backgroundColor = NSColor(AppTheme.canvas)
            window.contentView = view
            window.setContentSize(size)
            window.setFrameOrigin(NSPoint(x: 80, y: 80))
            window.orderFront(nil)
            view.layoutSubtreeIfNeeded()
            return window
        }

        func capture(_ window: NSWindow, suffix: String = "", title: String? = nil) {
            if let root = window.contentView?.superview ?? window.contentView { UIGallery.freeze(root) }
            record(UIGallery.grab(window), suffix: suffix, title: title)
        }

        /// Capture AppKit-drawn rows directly, including on systems without window capture.
        func capture(rows: Column, suffix: String) {
            UIGallery.freeze(rows)
            let bitmap = rows.bitmapImageRepForCachingDisplay(in: rows.bounds)
            if let bitmap { rows.cacheDisplay(in: rows.bounds, to: bitmap) }
            record(bitmap?.cgImage, suffix: suffix, title: nil)
        }

        func capture(stack windows: [NSWindow], top: NSWindow, region: NSRect, suffix: String = "", title: String? = nil) {
            for window in windows {
                if let root = window.contentView?.superview ?? window.contentView { UIGallery.freeze(root) }
            }
            record(UIGallery.grab(below: top, region: region), suffix: suffix, title: title)
        }

        func capture(screen region: NSRect, suffix: String = "", title: String? = nil) {
            record(UIGallery.grab(screen: region), suffix: suffix, title: title)
        }

        private func record(_ grabbed: CGImage?, suffix: String, title: String?) {
            guard let scene else { return }
            let id = suffix.isEmpty ? scene.id : "\(scene.id)-\(suffix)"
            let file = "\(id)-\(theme).png"
            let url = out.appendingPathComponent(file)
            guard let image = grabbed else {
                failures.append("\(id)：截不到图")
                print("✗ \(id)：截不到图")
                return
            }
            let rep = NSBitmapImageRep(cgImage: image)
            guard let png = rep.representation(using: .png, properties: [:]), (try? png.write(to: url)) != nil else {
                failures.append("\(id)：写不了 \(url.path)")
                print("✗ \(id)：写不了文件")
                return
            }
            var entry = Entry(id: id, area: scene.area, title: title ?? scene.title, file: file,
                              width: image.width, height: image.height)
            if let baseline {
                entry.diff = UIGallery.difference(image, baseline.appendingPathComponent(file),
                                                  writeMask: out.appendingPathComponent("\(id)-\(theme).diff.png"))
            }
            entries.append(entry)
            let change = entry.diff.map { $0 < 0 ? " · 和基线尺寸不同" : String(format: " · 变化 %.2f%%", $0 * 100) } ?? ""
            print("✓ \(id) \(image.width)x\(image.height)\(change)")
        }
    }


    static func run() -> Bool {
        let env = ProcessInfo.processInfo.environment
        guard let outPath = env["TEXO_UI_OUT"] else { print("✗ 要给 TEXO_UI_OUT"); return false }
        let out = URL(fileURLWithPath: outPath)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let theme = env["TEXO_SHOT_THEME"] == "light" ? "light" : "dark"
        let only = (env["TEXO_UI_ONLY"] ?? "").split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.finishLaunching()

        let shooter = Shooter(out: out, theme: theme, baseline: env["TEXO_UI_BASELINE"].map { URL(fileURLWithPath: $0) })
        for scene in scenes where only.isEmpty || only.contains(where: { scene.id.hasPrefix($0) }) {
            shooter.begin(scene)
            scene.shoot(shooter)
        }
        let manifest = out.appendingPathComponent("manifest-\(theme).json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(shooter.entries) { try? data.write(to: manifest) }
        print("UIGALLERY scenes=\(shooter.entries.count) failures=\(shooter.failures.count) manifest=\(manifest.path)")
        return shooter.failures.isEmpty
    }

    static var scenes: [Scene] {
        sidebarScenes + chromeScenes + stripScenes + conversationScenes + windowScenes + mainScenes + menuScenes
    }


    private typealias CreateImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?

    static func freeze(_ view: NSView) {
        func stop(_ layer: CALayer) {
            layer.removeAllAnimations()
            layer.sublayers?.forEach(stop)
        }
        if let layer = view.layer { stop(layer) }
        view.subviews.forEach(freeze)
        view.displayIfNeeded()
    }

    static func grab(_ window: NSWindow) -> CGImage? {
        ProbeSupport.settle(0.05)
        guard let handle = dlopen(nil, RTLD_NOW), let sym = dlsym(handle, "CGWindowListCreateImage") else { return nil }
        let create = unsafeBitCast(sym, to: CreateImage.self)
        return create(CGRect.null, 1 << 3, UInt32(window.windowNumber), (1 << 3) | (1 << 0))?.takeRetainedValue()
    }

    /// optionOnScreenBelowWindow = 1<<2, optionIncludingWindow = 1<<3.
    static func grab(below top: NSWindow, region: NSRect) -> CGImage? {
        ProbeSupport.settle(0.05)
        guard let handle = dlopen(nil, RTLD_NOW), let sym = dlsym(handle, "CGWindowListCreateImage"),
              let primary = NSScreen.screens.first else { return nil }
        let create = unsafeBitCast(sym, to: CreateImage.self)
        let rect = CGRect(x: region.minX, y: primary.frame.maxY - region.maxY, width: region.width, height: region.height)
        return create(rect, (1 << 2) | (1 << 3), UInt32(top.windowNumber), 1 << 3)?.takeRetainedValue()
    }

    /// optionOnScreenOnly = 1<<0, kCGNullWindowID = 0.
    static func grab(screen region: NSRect) -> CGImage? {
        ProbeSupport.settle(0.05)
        guard let handle = dlopen(nil, RTLD_NOW), let sym = dlsym(handle, "CGWindowListCreateImage"),
              let primary = NSScreen.screens.first else { return nil }
        let create = unsafeBitCast(sym, to: CreateImage.self)
        let rect = CGRect(x: region.minX, y: primary.frame.maxY - region.maxY, width: region.width, height: region.height)
        return create(rect, 1 << 0, 0, 1 << 3)?.takeRetainedValue()
    }

    static func difference(_ image: CGImage, _ baselineURL: URL, writeMask: URL) -> Double? {
        guard let base = NSImage(contentsOf: baselineURL)?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        guard base.width == image.width, base.height == image.height else { return -1 }
        let w = image.width, h = image.height
        func pixels(_ cg: CGImage) -> [UInt8] {
            var px = [UInt8](repeating: 0, count: w * h * 4)
            let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return px
        }
        let a = pixels(image), b = pixels(base)
        var mask = a
        var changed = 0
        for i in stride(from: 0, to: a.count, by: 4) {
            let delta = max(abs(Int(a[i]) - Int(b[i])), abs(Int(a[i + 1]) - Int(b[i + 1])), abs(Int(a[i + 2]) - Int(b[i + 2])))
            if delta > 8 {
                changed += 1
                mask[i] = 255; mask[i + 1] = 40; mask[i + 2] = 60; mask[i + 3] = 255
            } else {
                mask[i] = a[i] / 4; mask[i + 1] = a[i + 1] / 4; mask[i + 2] = a[i + 2] / 4
            }
        }
        if changed > 0 {
            mask.withUnsafeMutableBytes { raw in
                if let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                       space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                       bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                   let cg = ctx.makeImage(),
                   let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) {
                    try? png.write(to: writeMask)
                }
            }
        }
        return Double(changed) / Double(w * h)
    }


    static let projectDir = "/Users/demo/projects/texo"

    static func session(_ id: String, _ title: String, _ state: String = "idle", tool: String? = nil,
                        kind: ProbeSupport.FakeKind? = nil, code: Int32? = nil, why: String? = nil) -> Session {
        let resolved = kind ?? (tool != nil ? .agentStream(command: ["texo", "agent"], cwd: projectDir) : .terminal)
        return ProbeSupport.fakeSession(
            id: id, socket: "/tmp/uigallery-\(id).sock", pid: 0, kind: resolved, title: title, state: state,
            createdAt: 1_700_000_000, why: why, code: code, agent: tool.map { (tool: $0, cwd: projectDir) }
        )!
    }

    static func bits(priority: SidebarLayout.Priority = .none, tags: Set<String> = [], status: SidebarLayout.Status? = nil,
                     attention: Bool = false, interrupted: Bool = false, suspended: Bool = false,
                     note: String? = nil, machine: String? = nil, model: String? = nil) -> SidebarRowSnapshot.SessionBits {
        var bits = SidebarRowSnapshot.SessionBits(
            renaming: false, noting: false, note: note.map { SidebarLayout.Note(text: $0) }, priority: priority, tags: tags,
            status: status, suspended: suspended, interrupted: interrupted, wantsAttention: attention,
            needsNewerCore: false, needsHooks: false, webProfileName: nil)
        bits.tagColors = ["Client": .blue, "Backend": .orange, "发布": .green]
        bits.runtimeMetadata = SidebarSessionMetadata(machine: machine, machineName: machine, model: model)
        return bits
    }

    static func row(_ session: Session, depth: Int = 0, selected: Bool = false, bits: SidebarRowSnapshot.SessionBits = bits(),
                    documents: Int = 0, documentsExpanded: Bool = false, pinned: Bool = false,
                    changes: (total: Int, pending: Int) = (0, 0), changesExpanded: Bool = false,
                    guides: [Tree.SessionGuide] = []) -> SidebarNativeItem {
        .row(SidebarRowSnapshot(
            row: Tree.Row(node: .session(session), depth: depth, sessionGuides: guides), note: bits.note?.text ?? "", showsOpenedChange: false,
            selected: selected, changeCount: changes.total, pendingCount: changes.pending, expanded: changesExpanded,
            documentCount: documents, documentsExpanded: documentsExpanded, inRightColumn: pinned,
            session: bits, machineLabel: bits.runtimeMetadata?.machineLabel, folder: nil))
    }

    static func changeRow(_ file: FileChange, session: String, depth: Int) -> SidebarNativeItem {
        .row(SidebarRowSnapshot(
            row: Tree.Row(node: .change(file, session: session), depth: depth), note: "", showsOpenedChange: false,
            selected: false, changeCount: 0, pendingCount: 0, expanded: false, inRightColumn: false,
            session: nil, machineLabel: nil, folder: nil))
    }

    static func group(_ name: String, depth: Int = 0, collapsed: Bool = false, count: Int, cwd: String? = nil,
                      priority: SidebarLayout.Priority = .none, status: SidebarLayout.Status? = nil,
                      tags: Set<String> = []) -> SidebarNativeItem {
        let folder = SidebarLayout.Folder(id: "g-\(name)", name: name, collapsed: collapsed, cwd: cwd)
        var treeRow = Tree.Row(node: .folder(folder, children: []), depth: depth)
        treeRow.memberCount = count
        let folderBits = SidebarRowSnapshot.FolderBits(
            renaming: false, priority: priority, tags: tags, tagColors: ["Client": .blue, "Backend": .orange, "发布": .green],
            status: status,
            directories: DirectoryBindingPresentation(bindings: folder.bound, remotes: [], home: "/Users/demo"),
            count: count)
        return .row(SidebarRowSnapshot(
            row: treeRow, note: "", showsOpenedChange: false, selected: false, changeCount: 0, pendingCount: 0,
            expanded: false, inRightColumn: false, session: nil, machineLabel: nil, folder: folderBits))
    }
}
