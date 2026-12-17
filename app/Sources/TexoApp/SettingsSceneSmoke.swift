#if DEBUG
import AppKit

@MainActor
enum SettingsSceneSmoke {
    static func run(model: WorkspaceModel) {
        let env = ProcessInfo.processInfo.environment
        guard let home = env["TEXO_HOME"], !home.isEmpty else { exit(2) }
        AppAppearanceApplier.apply(env["TEXO_SHOT_THEME"] == "light" ? .light : .dark)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            exit(check(model: model) ? 0 : 1)
        }
    }

    private static func check(model: WorkspaceModel) -> Bool {
        for i in 0..<24 {
            guard var row = ProbeSupport.fakeSession(id: "test\(i)", socket: "/tmp/gallery-arch.sock", pid: UInt32(i + 1),
                kind: .agentStream(), title: "归档窗口布局检查 \(i)", createdAt: 1_765_320_000_000 + UInt64(i)) else { return false }
            row.archived = true
            model.updateForProbe(row)
        }
        var passed = true
        for stage in ["open", "scroll", "reopen"] {
            if stage != "scroll" {
                model.requestedSettingsPage = .archive
                model.openSettingsWindow()
                ProbeSupport.settle(0.8)
            }
            guard let root = NSApp.windows.filter({ $0.isVisible }).compactMap({
                $0.contentView?.descendants(SettingsRootView.self).first
            }).first, let window = root.window, let close = window.standardWindowButton(.closeButton)
            else { print("Settings window missing"); return false }
            if stage == "reopen", !window.isKeyWindow {
                NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
            }
            if stage == "scroll" {
                window.setContentSize(NSSize(width: 900, height: 560))
                ProbeSupport.settle(0.3)
                guard let scroll = root.descendants(NSScrollView.self).first else { return false }
                scroll.contentView.scroll(to: NSPoint(x: 0, y: 360))
                scroll.reflectScrolledClipView(scroll.contentView)
                guard scroll.contentView.bounds.minY > 0 else { return false }
            }
            ProbeSupport.settle(0.4)
            let y = window.frame.height - close.convert(close.bounds, to: nil).midY
            let top = window.frame.height - root.convert(root.bounds, to: nil).maxY
            print(stage, "transparent", window.titlebarAppearsTransparent, "title", window.titleVisibility.rawValue,
                  "separator", window.titlebarSeparatorStyle.rawValue, "button", y, "top", top, "page", root.displayedHeaderTitle)
            passed = passed && window.titlebarAppearsTransparent && window.titleVisibility == .hidden
                && window.titlebarSeparatorStyle == .none && abs(top) < 1 && root.page == .archive
                && root.visible && root.partCount > 0 && window.styleMask.contains(.fullSizeContentView)
                && abs(y - MacShell.inset - SettingsKit.Metrics.headerHeight / 2) < 1
            if let dir = ProcessInfo.processInfo.environment["TEXO_UI_OUT"] {
                guard let image = UIGallery.grab(window),
                      let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
                else { return false }
                do { try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(stage + ".png")) }
                catch { print(error); return false }
            }
            if stage == "scroll" {
                window.performClose(nil)
                ProbeSupport.settle(0.3)
                guard !window.isVisible else { return false }
            }
        }
        return passed
    }
}
#endif
