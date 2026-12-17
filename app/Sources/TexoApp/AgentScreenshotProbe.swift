import AppKit
import TexoCore
import SwiftUI

/// Exercise the process/file boundary without opening the user's system picker.
enum AgentScreenshotProbe {
    private final class Connection: AgentPanelConnection, @unchecked Sendable {
        var prompts: [[String: Any]] = []
        func send(_ object: [String: Any]) throws {
            if object["type"] as? String == "prompt" { prompts.append(object) }
        }
        func detach() {}
    }
    @MainActor private final class Picker: AgentScreenshotCapturing {
        var calls = 0
        var reply: CheckedContinuation<AgentAttachmentFile?, any Error>?
        func capture() async throws -> AgentAttachmentFile? {
            calls += 1
            return try await withCheckedThrowingContinuation { reply = $0 }
        }
        func finish(_ file: AgentAttachmentFile?) { reply?.resume(returning: file); reply = nil }
    }

    @MainActor static func run() -> Bool {
        let root = ProbeSupport.claimProbeRoot("agent-screenshot")
        defer { ProbeSupport.releaseProbeRoot(root) }
        var ok = true
        func check(_ name: String, _ value: Bool) { print("\(value ? "PASS" : "FAIL") \(name)"); ok = value && ok }
        func feed(_ model: AgentStreamModel, _ capabilities: [String]) {
            let event: [String: Any] = ["type": "session_started", "seq": 1, "agent": "texo-agent", "capabilities": capabilities]
            model.ingestForProbe(String(decoding: try! JSONSerialization.data(withJSONObject: event), as: UTF8.self))
            model.ingestForProbe(#"{"type":"configuration_applied","seq":2,"model":"test"}"#)
        }
        let fixture = NSImage(size: NSSize(width: 160, height: 96))
        fixture.lockFocus()
        NSColor(calibratedWhite: 0.15, alpha: 1).setFill(); NSRect(x: 0, y: 0, width: 160, height: 96).fill()
        NSColor.systemBlue.setFill(); NSRect(x: 12, y: 12, width: 136, height: 8).fill()
        NSAttributedString(string: "截图预览", attributes: [.font: NSFont.systemFont(ofSize: 20), .foregroundColor: NSColor.white])
            .draw(at: NSPoint(x: 12, y: 44))
        fixture.unlockFocus()
        let png = NSBitmapImageRep(data: fixture.tiffRepresentation!)!.representation(using: .png, properties: [:])!
        let image = AgentAttachmentFile(data: png, name: "截图.png", mime: "image/png")
        let picker = Picker(), wire = Connection()
        let model = AgentStreamModel(probeSessionID: "capture", agentRemote: "remote", connection: wire, screenshots: picker)
        defer { model.detach() }
        feed(model, ["prompt", "images", "files", "steer"])
        model.composer.draft = "看看这里"
        model.captureScreenshot(); model.captureScreenshot()
        check("one picker per session and sending waits for capture", ProbeSupport.waitFor { picker.calls == 1 }
            && model.capturingScreenshot && !model.canSubmit(model.composer.draft) && !model.send("too soon"))
        picker.finish(image)
        check("remote draft receives a preview without sending", ProbeSupport.waitFor { !model.capturingScreenshot }
            && model.pendingImages.first?.preview != nil && model.composer.draft == "看看这里" && wire.prompts.isEmpty)
        check("screenshot uses the existing remote attachment payload", model.composer.submit(using: model.send)
            && (wire.prompts.last?["images"] as? [[String: String]])?.first?["base64"] == png.base64EncodedString())
        model.composer.draft = "取消后保留"
        model.captureScreenshot()
        _ = ProbeSupport.waitFor { picker.reply != nil }
        picker.finish(nil)
        check("Esc leaves draft, attachments and prompt count unchanged", ProbeSupport.waitFor { !model.capturingScreenshot }
            && model.composer.draft == "取消后保留" && !model.hasPendingAttachments && wire.prompts.count == 1)
        model.captureScreenshot()
        _ = ProbeSupport.waitFor { picker.reply != nil }
        picker.reply?.resume(throwing: AgentScreenshotService.CaptureError.permission); picker.reply = nil
        check("permission failure is actionable and unlocks capture", ProbeSupport.waitFor { !model.capturingScreenshot }
            && model.error == L10n.tr("Allow Texo in System Settings → Privacy & Security → Screen & System Audio Recording, then retry. Reopen Texo if prompted.")
            && model.composer.draft == "取消后保留")

        let window = ProbeSupport.OffscreenWindow(contentRect: NSRect(x: -10000, y: -10000, width: 420, height: 260),
            styleMask: [.borderless], backing: .buffered, defer: false)
        model.error = nil
        let host = NSHostingView(rootView: AgentComposerView(model: model, style: .current)
            .frame(width: 420, height: 260).background(AppTheme.canvas).preferredColorScheme(.dark))
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host; window.orderFront(nil)
        defer { window.orderOut(nil) }
        ProbeSupport.settle(0.3)
        func editor(_ view: NSView) -> NSTextView? {
            if let text = view as? NSTextView { return text }
            return view.subviews.lazy.compactMap(editor).first
        }
        let textFrame = editor(host).map { $0.convert($0.bounds, to: nil) }
        check("narrow composer keeps its input within bounds", textFrame.map {
            $0.minX >= 0 && $0.maxX <= 420 && $0.width > 100
        } == true)
        // Click the visible + button. Capture only the tracking popup, then invoke its real menu item.
        func attachmentButton(in view: NSView) -> NativeCustomButton? {
            guard !view.isHidden else { return nil }
            if let button = view as? NativeCustomButton, button.accessibilityCustomLabel == "Add Attachment" {
                return button
            }
            return view.subviews.lazy.compactMap { attachmentButton(in: $0) }.first
        }
        func selectScreenshot() -> Bool {
            guard let button = attachmentButton(in: host), button.isEnabled, !button.visibleRect.isEmpty else { return false }
            let point = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
            var popup: NSMenu?
            let original = MenuAnchor.present
            MenuAnchor.present = { menu, anchor in
                if anchor === button.menuAnchor?.view { popup = menu }
            }
            defer { MenuAnchor.present = original }
            window.makeKey()
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { return false }
                window.sendEvent(event)
            }
            guard let popup, let index = popup.items.firstIndex(where: {
                $0.title == L10n.tr("Screenshot") && $0.isEnabled && !$0.isHidden && $0.action != nil && $0.target != nil
            }) else { return false }
            popup.performActionForItem(at: index)
            return true
        }
        let before = picker.calls
        check("production + menu screenshot action invokes capture", selectScreenshot()
            && ProbeSupport.waitFor { picker.reply != nil } && picker.calls == before + 1)
        picker.finish(image)
        check("button capture renders a pending thumbnail", ProbeSupport.waitFor { !model.capturingScreenshot } && model.pendingImages.first?.preview != nil)
        ProbeSupport.settle(0.1)
        func thumbnail(in root: NSView) -> NativeImageThumbnailButton? {
            if let thumb = root as? NativeImageThumbnailButton { return thumb }
            return root.subviews.lazy.compactMap { thumbnail(in: $0) }.first
        }
        let initialThumbnail = thumbnail(in: host)
        host.needsLayout = true
        host.layoutSubtreeIfNeeded()
        check("repeated layout retains the visible attachment control",
              initialThumbnail?.visibleRect.isEmpty == false && thumbnail(in: host) === initialThumbnail)
        if let path = ProcessInfo.processInfo.environment["TEXO_SHOT"], let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
        if let image = model.pendingImages.first { model.removePending(image.id) }
        check("removing the attachment clears its thumbnail", ProbeSupport.waitFor { thumbnail(in: host) == nil })

        let files = AgentStreamModel(probeSessionID: "files", connection: Connection(), screenshots: picker)
        defer { files.detach() }
        feed(files, ["prompt", "files"])
        files.captureScreenshot(); _ = ProbeSupport.waitFor { picker.reply != nil }; picker.finish(image)
        check("file-only agents receive the screenshot as a file", ProbeSupport.waitFor { !files.capturingScreenshot }
            && files.pendingFiles.first?.mime == "image/png" && files.pendingImages.isEmpty)
        for _ in 0..<7 { files.attach(data: png, name: "a.png", mime: "image/png") }
        let calls = picker.calls
        files.captureScreenshot()
        check("attachment limit rejects capture before opening picker", picker.calls == calls && files.error == L10n.tr("Up to 8 attachments at a time"))
        let unsupported = AgentStreamModel(probeSessionID: "unsupported", connection: Connection(), screenshots: picker)
        feed(unsupported, ["prompt"]); unsupported.captureScreenshot()
        let offline = AgentStreamModel(probeSessionID: "offline", screenshots: picker)
        offline.captureScreenshot()
        ProbeSupport.settle(0.05)
        check("offline and unsupported agents never open a picker", picker.calls == calls)
        unsupported.detach(); offline.detach()
        model.captureScreenshot(); _ = ProbeSupport.waitFor { picker.reply != nil }; model.detach(); picker.finish(image)
        check("closing a session discards late capture output", ProbeSupport.waitFor { !model.capturingScreenshot } && !model.hasPendingAttachments)

        do {
            let script = root.appendingPathComponent("capture.py")
            let record = root.appendingPathComponent("output-path")
            try """
            import base64, pathlib, sys, time
            mode, record, output = sys.argv[1:]
            pathlib.Path(record).write_text(output)
            if mode == 'cancel': sys.exit(1)
            if mode == 'failure': sys.exit(2)
            if mode == 'wait': time.sleep(60)
            pathlib.Path(output).write_bytes(base64.b64decode('\(png.base64EncodedString())'))
            """.write(to: script, atomically: true, encoding: .utf8)
            func service(_ mode: String, access: Bool = true) -> AgentScreenshotService {
                AgentScreenshotService(access: { access }, command: ["/usr/bin/python3", script.path, mode, record.path])
            }
            func run(_ service: AgentScreenshotService) -> Result<AgentAttachmentFile?, any Error>? {
                var result: Result<AgentAttachmentFile?, any Error>?
                Task {
                    do { result = .success(try await service.capture()) }
                    catch { result = .failure(error) }
                }
                _ = ProbeSupport.waitFor { result != nil }
                return result
            }
            if case .success(let file) = run(service("success")) {
                check("capture process returns PNG bytes and MIME", file?.data == png && file?.mime == "image/png")
            } else { check("capture process returns PNG bytes and MIME", false) }
            let output = try String(contentsOf: record, encoding: .utf8)
            check("temporary screenshot directory is removed", !FileManager.default.fileExists(atPath: URL(fileURLWithPath: output).deletingLastPathComponent().path))
            if case .success(nil) = run(service("cancel")) { check("system Esc is a silent cancellation", true) }
            else { check("system Esc is a silent cancellation", false) }
            if case .failure = run(service("failure")) { check("capture process failure is reported", true) }
            else { check("capture process failure is reported", false) }
            if case .failure = run(service("success", access: false)) { check("denied access fails before launching capture", true) }
            else { check("denied access fails before launching capture", false) }
            try FileManager.default.removeItem(at: record)
            let waiting = service("wait")
            var cancelled = false
            let task = Task {
                do { _ = try await waiting.capture() }
                catch is CancellationError { cancelled = true }
                catch {}
            }
            check("capture runs asynchronously while selecting", ProbeSupport.waitFor { FileManager.default.fileExists(atPath: record.path) })
            if case .failure(let error) = run(waiting) {
                check("concurrent sessions share a single system picker", error as? AgentScreenshotService.CaptureError == .busy)
            } else { check("concurrent sessions share a single system picker", false) }
            task.cancel()
            check("task cancellation stops the process and clears temporary files", ProbeSupport.waitFor { cancelled }
                && (try? String(contentsOf: record, encoding: .utf8)).map { !FileManager.default.fileExists(atPath: URL(fileURLWithPath: $0).deletingLastPathComponent().path) } == true)
        } catch { check("screenshot process fixtures", false); print(error) }
        return ok
    }
}
