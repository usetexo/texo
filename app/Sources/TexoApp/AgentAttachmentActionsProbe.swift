import AppKit
import TexoCore
import SwiftUI

enum AgentAttachmentActionsProbe {
    private final class Connection: AgentPanelConnection, @unchecked Sendable {
        func send(_ object: [String: Any]) throws {}
        func detach() {}
    }

    private final class Script: @unchecked Sendable {
        private var steps: [Result<BrokerResponse, Error>]
        init(_ steps: [Result<BrokerResponse, Error>]) { self.steps = steps }
        func next() throws -> BrokerResponse {
            guard !steps.isEmpty else { throw BrokerClient.ClientError.failed("脚本用完了") }
            return try steps.removeFirst().get()
        }
    }

    private struct RemoteAttachments: RemoteFileReading {
        static let body = "# 远端正文\n"
        func data(remote: String, path: String, limit: Int) async throws -> Data {
            throw RemoteFileError.failed("\(remote) 未连接")
        }
        func attachment(remote: String, session: String, name: String, limit: Int) async throws -> Data {
            guard remote == "core" else { throw RemoteFileError.failed("\(remote) 未连接") }
            return Data(Self.body.utf8)
        }
    }

    @MainActor static func run() -> Bool {
        let root = ProbeSupport.claimProbeRoot("attachment-actions")
        defer { ProbeSupport.releaseProbeRoot(root) }
        var ok = true
        func check(_ name: String, _ value: Bool) { print("\(value ? "PASS" : "FAIL") \(name)"); ok = ok && value }
        func feed(_ model: AgentStreamModel, id: String, name: String = "需求 #1%.md") {
            let event: [String: Any] = ["type":"user_message", "seq":2, "text":"附件", "files":[
                ["id":id, "name":name, "mime":"text/markdown", "path":"/untrusted/path.md"]]]
            model.ingestForProbe(String(decoding: try! JSONSerialization.data(withJSONObject: event), as: UTF8.self))
        }
        func slot(_ model: AgentStreamModel) -> TranscriptRowSnapshot.FileSlot? {
            model.snapshots.compactMap { snapshot -> TranscriptRowSnapshot.FileSlot? in
                guard case .user(let row) = snapshot.kind else { return nil }
                return row.files.first
            }.last
        }
        let id = "stored-需求 #1%20.md"
        let directory = AgentAttachmentService.directory(session: "actions")
        try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let source = directory.appendingPathComponent(id)
        try! Data("# 文件内容\n".utf8).write(to: source)
        let model = AgentStreamModel(probeSessionID: "actions")
        defer { model.detach() }
        feed(model, id: id)
        guard let file = slot(model) else { check("file reaches rendered snapshot", false); return false }
        check("local path resolves inside this session instead of trusting event path", file.url == source)
        let restored = AgentStreamModel(probeSessionID: "actions")
        defer { restored.detach() }
        try! restored.restorePanelForProbe(model.cachedPanelForProbe())
        check("cached history restores the same attachment address", slot(restored)?.url == source)
        let invalid = AgentStreamModel(probeSessionID: "actions")
        defer { invalid.detach() }
        feed(invalid, id: "../outside.md")
        check("attachment IDs cannot escape the session directory", slot(invalid)?.url == nil)
        let remote = AgentStreamModel(probeSessionID: "actions", agentRemote: "core")
        defer { remote.detach() }
        feed(remote, id: id)
        check("remote history never resolves to an identically named local file",
              slot(remote)?.url == nil && slot(remote)?.remote?.remote == "core"
              && slot(remote)?.remote?.stored == id && slot(remote)?.unavailableReason == nil)
        let pending = AgentStreamModel(probeSessionID: "pending", connection: Connection())
        defer { pending.detach() }
        pending.ingestForProbe(#"{"type":"session_started","seq":1,"agent":"texo-agent","capabilities":["prompt","files"]}"#)
        pending.ingestForProbe(#"{"type":"configuration_applied","seq":2}"#)
        pending.attach(data: Data("draft".utf8), name: "草稿.md", mime: "text/markdown")
        check("file-only prompt is accepted", pending.send(""))
        check("unconfirmed attachments expose no made-up saved path", slot(pending)?.url == nil && slot(pending)?.unavailableReason == L10n.tr("Attachment delivery is unconfirmed; open or copy the path once confirmed"))

        let service = AgentAttachmentOpenService(previewDirectory: root.appendingPathComponent("previews"))
        let actions = AgentAttachmentActionsViewModel(files: service)
        func open(_ value: TranscriptRowSnapshot.FileSlot, using target: AgentAttachmentActionsViewModel? = nil,
                  files: any RemoteFileReading = UnavailableRemoteFiles()) -> URL? {
            var finished = false
            var result: URL?
            Task { result = await (target ?? actions).open(value, remoteFiles: files); finished = true }
            _ = ProbeSupport.waitFor(timeout: 3) { finished }
            return result
        }
        check("opening a named attachment preserves its actual saved URL", open(file, files: RemoteAttachments()) == source)
        let native = directory.appendingPathComponent("attachment_native")
        try! Data("# 原始正文".utf8).write(to: native)
        let nativeSlot = TranscriptRowSnapshot.FileSlot(id: "native", name: file.name, mime: file.mime, url: native, unavailableReason: nil)
        let preview = open(nativeSlot)
        check("extensionless runtime IDs open with the original filename", preview?.lastPathComponent == file.name && preview?.pathExtension == "md")
        check("named preview preserves the attachment bytes", preview.flatMap { try? Data(contentsOf: $0) } == Data("# 原始正文".utf8))
        try! Data("# 更新正文".utf8).write(to: native)
        let refreshed = open(nativeSlot)
        check("reopening refreshes an existing named preview", refreshed.flatMap { try? Data(contentsOf: $0) } == Data("# 更新正文".utf8))
        let other = directory.appendingPathComponent("another_native")
        try! Data("other".utf8).write(to: other)
        let otherSlot = TranscriptRowSnapshot.FileSlot(id: "other", name: file.name, mime: file.mime, url: other, unavailableReason: nil)
        check("same-name attachments have distinct preview paths", open(otherSlot) != preview)
        let missing = directory.appendingPathComponent("missing.md")
        let missingSlot = TranscriptRowSnapshot.FileSlot(id: "missing", name: "missing.md", mime: file.mime, url: missing, unavailableReason: nil)
        check("missing file fails without returning an open URL", open(missingSlot) == nil && actions.error != nil)
        let separateActions = AgentAttachmentActionsViewModel(files: service)
        _ = open(file, using: separateActions)
        check("another attachment succeeding does not clear this attachment's error", actions.error != nil && separateActions.error == nil)
        try! Data("restored".utf8).write(to: missing)
        check("successful retry clears only its own failure", open(missingSlot) == missing && actions.error == nil)
        let folderSlot = TranscriptRowSnapshot.FileSlot(id: "directory", name: "directory", mime: "", url: directory, unavailableReason: nil)
        check("directories cannot be opened as attachments", open(folderSlot) == nil)
        let large = directory.appendingPathComponent("large.bin")
        FileManager.default.createFile(atPath: large.path, contents: nil)
        let handle = try! FileHandle(forWritingTo: large)
        try! handle.truncate(atOffset: 20 * 1024 * 1024 + 1); try! handle.close()
        let largeSlot = TranscriptRowSnapshot.FileSlot(id: "large", name: "large.bin", mime: "", url: large, unavailableReason: nil)
        check("oversized files are rejected before opening", open(largeSlot) == nil)

        if let remoteSlot = slot(remote) {
            let opened = open(remoteSlot, files: RemoteAttachments())
            check("a remote attachment opens from the bytes fetched off that machine",
                  opened?.lastPathComponent == remoteSlot.name
                  && opened.flatMap { try? Data(contentsOf: $0) } == Data(RemoteAttachments.body.utf8))
        } else {
            check("a remote attachment opens from the bytes fetched off that machine", false)
        }
        let offlineSlot = TranscriptRowSnapshot.FileSlot(
            id: "offline", name: "offline.md", mime: "", url: nil, unavailableReason: nil,
            remote: .init(remote: "uwadev", session: "actions", stored: "offline"))
        let offline = AgentAttachmentActionsViewModel(files: service)
        check("an unreachable machine reports a remote failure instead of a local one",
              open(offlineSlot, using: offline, files: RemoteAttachments()) == nil
              && offline.error?.contains(L10n.tr("That machine may be offline; reconnect and try again.")) == true)

        func assemble(_ steps: [Result<BrokerResponse, Error>], limit: Int = 20 * 1024 * 1024) -> Result<Data, Error> {
            let pending = Script(steps)
            var outcome: Result<Data, Error> = .failure(RemoteFileError.failed("没跑完"))
            var done = false
            Task {
                do {
                    let data = try await readChunkedFile(remote: "core", limit: limit) { _, _ in
                        try pending.next()
                    }
                    outcome = .success(data)
                } catch { outcome = .failure(error) }
                done = true
            }
            _ = ProbeSupport.waitFor(timeout: 3) { done }
            return outcome
        }
        check("chunked reads assemble in order",
              (try? assemble([.success(.file(data: Data("abc".utf8), size: 6)),
                              .success(.file(data: Data("def".utf8), size: 6)),
                              .success(.file(data: Data(), size: 6))]).get()) == Data("abcdef".utf8))
        check("an empty file finishes without a second read",
              (try? assemble([.success(.file(data: Data(), size: 0))]).get()) == Data())
        check("a size that does not add up is an incomplete read, not a short file",
              (try? assemble([.success(.file(data: Data("abc".utf8), size: 6)),
                              .success(.file(data: Data(), size: 6))]).get()) == nil)
        check("a file over the caller's limit is refused before it is fetched",
              (try? assemble([.success(.file(data: Data("abc".utf8), size: 100))], limit: 20).get()) == nil)
        let oldBroker = assemble([.failure(BrokerClient.ClientError.failed("unknown variant `read_file`, expected one of ..."))])
        if case let .failure(error) = oldBroker, case let RemoteFileError.unsupported(remote) = error {
            check("an old broker is reported by name, not as a missing file", remote == "core")
        } else {
            check("an old broker is reported by name, not as a missing file", false)
        }

        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var opened: URL?
        let window = ProbeSupport.OffscreenWindow(contentRect: NSRect(x: -10000, y: -10000, width: 360, height: 160),
            styleMask: [.titled], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        func mount(_ value: TranscriptRowSnapshot.FileSlot) -> NSHostingView<AnyView> {
            let host = NSHostingView(rootView: AnyView(AgentMessageFileView(file: value, style: .current, pasteboard: board)
                .padding(16).frame(width: 360, height: 160, alignment: .top)
                .background(AppTheme.canvas).preferredColorScheme(.dark)
                .environment(\.openURL, OpenURLAction { opened = $0; return .handled })))
            window.contentView = host; window.makeKeyAndOrderFront(nil)
            host.layoutSubtreeIfNeeded(); ProbeSupport.settle(0.2)
            return host
        }
        let host = mount(file)
        guard let island = ContextMenuIsland.registered.allObjects.first(where: { $0.window === window }) else {
            check("attachment has an actual native context menu", false); return false
        }
        let center = island.convert(NSPoint(x: island.bounds.midX, y: island.bounds.midY), to: nil)
        print("TRACE attachment click key=\(window.isKeyWindow) point=\(center) hit=\(String(describing: host.hitTest(host.convert(center, from: nil))))")
        for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
            let event = NSEvent.mouseEvent(with: type, location: center, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)!
            window.sendEvent(event)
            ProbeSupport.settle(0.1)
        }
        check("clicking the rendered card reaches the application's open handler", ProbeSupport.waitFor(timeout: 3) { opened == source })
        for x in [CGFloat(22), island.bounds.width - 16] {
            opened = nil
            let point = island.convert(NSPoint(x: x, y: island.bounds.midY), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)!
                window.sendEvent(event)
                ProbeSupport.settle(0.05)
            }
            check("icon and trailing decoration allow attachment clicks at x=\(Int(x))", ProbeSupport.waitFor(timeout: 3) { opened == source })
        }
        let menu = island.build()
        check("附件右键菜单是原生 NSMenu：段标题分组、不插分隔线（\(menu.items.map(\.title))）",
              menu.items.filter(\.isSectionHeader).map(\.title) == ["Open", "Copy"] && menu.items.count == 6)
        func perform(_ title: String, in menu: NSMenu) -> Bool {
            guard let index = menu.items.firstIndex(where: { $0.title == title && $0.isEnabled }) else { return false }
            menu.performActionForItem(at: index); ProbeSupport.settle(0.05)
            return true
        }
        check("path copy uses the real path including spaces and literal percent signs", perform(L10n.tr("Copy File Path"), in: menu) && board.string(forType: .string) == source.path)
        let copiedLink = perform(L10n.tr("Copy File Link"), in: menu) ? board.string(forType: .string) : nil
        check("file-link copy round-trips special characters without double encoding", copiedLink == source.absoluteString && copiedLink.flatMap(URL.init(string:))?.path == source.path)
        check("filename copy retains the human name instead of the stored ID", perform(L10n.tr("Copy File Name"), in: menu) && board.string(forType: .string) == file.name)
        opened = nil
        check("context-menu Open is available", perform(L10n.tr("Open Attachment"), in: menu))
        check("context-menu Open uses the same app handler", ProbeSupport.waitFor(timeout: 3) { opened == source })
        if let path = ProcessInfo.processInfo.environment["TEXO_SHOT"], let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
        guard let remoteFile = slot(remote) else { return false }
        _ = mount(remoteFile)
        let remoteMenu = ContextMenuIsland.registered.allObjects.first(where: { $0.window === window })?.build()
        check("remote cards open through the machine that holds the bytes", remoteMenu.map { menu in
            menu.item(withTitle: L10n.tr("Open Attachment"))?.isEnabled == true
        } == true)
        check("remote cards still have no local path or link to copy", remoteMenu.map { menu in
            [L10n.tr("Copy File Path"), L10n.tr("Copy File Link")].allSatisfy { title in menu.item(withTitle: title)?.isEnabled == false }
        } == true)
        check("remote cards still allow filename copying", remoteMenu.map { perform(L10n.tr("Copy File Name"), in: $0) } == true && board.string(forType: .string) == file.name)
        return ok
    }
}
