import AppKit
import TexoCore
import Quartz
import SwiftUI

enum WordDocumentProbe {
    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ name: String, _ value: Bool) {
            print("\(value ? "✓" : "✗") \(name)"); ok = ok && value
        }
        let sample = ProcessInfo.processInfo.environment["TEXO_WORD_SAMPLE"]
        let path = sample ?? "/tmp/石墨表格数据冲突说明.docx"
        let encoded = String(decoding: try! JSONEncoder().encode(path), as: UTF8.self)
        let reference = ":codex-file-citation{path=\(encoded) purpose=\"output\"}"
        let source = "已整理为 2 页 Word，仅保留石墨表格中的冲突及待核对项，已检查排版。\n\n\(reference)\n后续正文。"
        let blocks = AgentMarkdown.parse(source)
        let built = AgentProse.build(blocks, style: MarkdownDocumentView.style)
        let name = (path as NSString).lastPathComponent
        func link(in text: NSAttributedString) -> URL? {
            var result: URL?
            text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { value, _, _ in
                if let url = value as? URL, url.isFileURL { result = url }
            }
            return result
        }
        check("引用与相邻正文分块", blocks.count == 3)
        check("正文显示文件名并隐藏原始指令", built.text.string.contains(name) && !built.text.string.contains(":codex-file-citation"))
        check("文件名指向完整中文路径", link(in: built.text)?.path == path)
        for text in ["```\n\(reference)\n```", "~~~\n\(reference)\n~~~", "`\(reference)`", "    \(reference)", String(reference.dropLast())] {
            let result = AgentProse.build(AgentMarkdown.parse(text), style: MarkdownDocumentView.style)
            check("代码和未完成的指令保持原文", link(in: result.text) == nil && result.text.string.contains(":codex-file-citation"))
        }
        for end in reference.indices { _ = AgentMarkdown.parse(String(reference[..<end])) }
        check("每个流式前缀都正常完成解析", true)

        let model = AgentStreamModel(probeSessionID: "word-document")
        defer { model.detach() }
        model.ingestForProbe(String(decoding: try! JSONSerialization.data(withJSONObject: [
            "type": "assistant_message", "seq": 1, "item": "word", "text": source,
        ]), as: UTF8.self))
        let visible = ProcessInfo.processInfo.environment["TEXO_WORD_VISIBLE"] == "1"
        let window = ProbeSupport.OffscreenWindow(contentRect: NSRect(x: visible ? 160 : -10000, y: visible ? 100 : -10000, width: 920, height: 900),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.title = "ctx · Word 预览验证"
        defer { window.orderOut(nil) }
        var proseOpened: URL?
        let prose = NSHostingView(rootView: AgentMarkdownView(text: source, bodySize: 14)
            .environment(\.openURL, OpenURLAction { proseOpened = $0; return .handled })
            .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(AppTheme.surface).preferredColorScheme(.dark))
        window.contentView = prose; window.orderFront(nil)
        ProbeSupport.settle(0.3)
        func card(in view: NSView) -> AgentFileCardButton? {
            (view as? AgentFileCardButton) ?? view.subviews.lazy.compactMap { card(in: $0) }.first
        }
        let defaultCard = card(in: prose)
        check("普通对话显示 Word 文件卡片", defaultCard?.citation.path == path && defaultCard?.title == name)
        check("卡片辅助功能包含完整文件名", defaultCard?.accessibilityLabel()?.contains(name) == true)
        defaultCard?.performClick(nil)
        check("点击整张卡片交给应用打开入口", proseOpened?.path == path)
        func shot(_ view: NSView, _ name: String) {
            guard let directory = ProcessInfo.processInfo.environment["TEXO_WORD_SHOTS"] else { return }
            view.layoutSubtreeIfNeeded()
            if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: rep)
                try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
            }
        }
        shot(prose, "file-reference")
        var textKitOpened: URL?
        let textKit = NSHostingView(rootView: TranscriptTextView(model: model, onToggle: {
            if case .link(let raw) = $0 { textKitOpened = URL(string: raw) }
        }, foreground: NSColor(AppTheme.text), background: NSColor(AppTheme.canvas)).preferredColorScheme(.dark))
        window.contentView = textKit
        func transcript(in view: NSView) -> NSTextView? {
            (view as? NSTextView) ?? view.subviews.lazy.compactMap { transcript(in: $0) }.first
        }
        var attachment: AgentFileCardAttachment?
        var attachmentIndex = 0
        check("TextKit 对话实际显示同一文件卡片", ProbeSupport.waitFor(timeout: 3) {
            textKit.layoutSubtreeIfNeeded()
            if let text = transcript(in: textKit), let storage = text.textStorage {
                storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
                    if let card = value as? AgentFileCardAttachment { attachment = card; attachmentIndex = range.location }
                }
            }
            return attachment?.citation.path == path && attachment?.image?.size.height == AgentFileCardButton.height
        })
        if let text = transcript(in: textKit), let keeper = text.delegate as? TranscriptTextView.Keeper {
            _ = keeper.textView(text, clickedOnLink: URL(fileURLWithPath: path), at: attachmentIndex)
        }
        check("TextKit 卡片点击交给应用打开入口", textKitOpened?.path == path)
        shot(textKit, "file-reference-textkit")
        window.setContentSize(NSSize(width: 320, height: 360))
        ProbeSupport.settle(0.2)
        shot(textKit, "file-reference-textkit-narrow")
        check("TextKit 窄窗口卡片仍在可见宽度内", (attachment?.image?.size.width ?? 1000) <= 320)

        let longPath = "/tmp/石墨表格数据冲突说明与待核对事项_更新数据服务映射_2026年10月15日_最终审阅版.docx"
        let longEncoded = String(decoding: try! JSONEncoder().encode(longPath), as: UTF8.self)
        var narrowOpened: URL?
        let narrow = NSHostingView(rootView: AgentMarkdownView(text: ":codex-file-citation{path=\(longEncoded) purpose=\"output\"}", bodySize: 14)
            .environment(\.openURL, OpenURLAction { narrowOpened = $0; return .handled })
            .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(AppTheme.canvas).preferredColorScheme(.dark))
        window.contentView = narrow
        ProbeSupport.settle(0.2)
        check("窄窗口长文件名卡片不会撑宽消息", (card(in: narrow)?.bounds.width ?? 1000) <= 272)
        card(in: narrow)?.performClick(nil)
        check("截断显示仍打开完整文件路径", narrowOpened?.path == longPath)
        shot(narrow, "file-reference-narrow")
        window.setContentSize(NSSize(width: 920, height: 900))
        guard sample != nil else { print("未指定 TEXO_WORD_SAMPLE，跳过实际 Word 预览"); return ok }
        check("实际文档路由到文件面板", Files.openTarget(path: path) == .files)
        let browser = FileBrowser(path: path)
        let host = NSHostingView(rootView: FilesView(browser: browser, onNewTerminal: { _ in }))
        window.contentView = host
        func preview(in view: NSView) -> QLPreviewView? {
            (view as? QLPreviewView) ?? view.subviews.lazy.compactMap { preview(in: $0) }.first
        }
        check("文件面板实际创建原生 Word 预览", ProbeSupport.waitFor(timeout: 10) {
            host.layoutSubtreeIfNeeded()
            return browser.preview == .word && preview(in: host)?.previewItem?.previewItemURL?.path == path
        })
        ProbeSupport.settle(3)
        shot(host, "word-preview")
        if visible {
            print("WORD_PROBE_WINDOW=\(window.windowNumber)")
            ProbeSupport.settle(45)
        }
        browser.closeViewing()
        check("回目录后移除预览", ProbeSupport.waitFor(timeout: 3) { preview(in: host) == nil })
        if let entry = browser.entries.first(where: { $0.path == path }) {
            Task { await browser.open(entry) }
            check("再次打开仍能加载文档", ProbeSupport.waitFor(timeout: 5) { preview(in: host)?.previewItem?.previewItemURL?.path == path })
        }
        return ok
    }
}
