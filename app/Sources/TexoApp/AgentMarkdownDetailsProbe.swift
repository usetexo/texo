import AppKit
import TexoCore
import SwiftUI

enum AgentMarkdownDetailsProbe {
    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ name: String, _ value: Bool) {
            print("\(value ? "✓" : "✗") \(name)"); ok = ok && value
        }
        func details(_ source: String) -> [AgentMarkdownDetails] {
            AgentMarkdown.parse(source).compactMap { if case .details(let value) = $0 { value } else { nil } }
        }
        let source = "前文\n<details>\n<summary>发布和双入口摘流证据</summary>\n\n**证据正文**\n\n</details>\n后文"
        let parsed = AgentMarkdown.parse(source)
        check("截图中的标签成为默认收起的折叠块", parsed.count == 3 && details(source).first?.summary == "发布和双入口摘流证据" && details(source).first?.defaultExpanded == false)
        check("一行标签和结束标签后的正文都保留", AgentMarkdown.parse("<details><summary>标题</summary>正文</details>尾文").count == 2 && details("<details><summary>标题</summary>正文</details>").first?.body.contains("正文") == true)
        check("open 属性默认展开", details("<DETAILS open=\"open\"><SUMMARY>标题</SUMMARY>正文</DETAILS>").first?.defaultExpanded == true)
        check("属性值中的 open 不误判", details("<details data-label=\"keep open ready\" data-open='yes'><summary>标题</summary>正文</details>").first?.defaultExpanded == false)
        check("无 summary 保留正文并显示详情", details("<details>正文</details>").first?.summary == L10n.tr("Details") && details("<details>正文</details>").first?.body == "正文")
        let nested = "<details><summary>外层</summary>\n<details><summary>内层</summary>内文</details>\n外文\n</details>\n尾文"
        check("嵌套闭标签不提前结束外层", details(nested).first?.body.contains("外文") == true && details(details(nested).first!.body).first?.summary == "内层")
        let fenced = "<details><summary>代码示例</summary>\n```html\n</details>\n```\n`</details>`\n真实正文\n</details>"
        check("围栏与行内代码的闭标签不参与配对", details(fenced).first?.body.contains("真实正文") == true)
        for example in ["```html\n<details><summary>示例</summary>x</details>\n```", "    <details><summary>示例</summary>x</details>", "`<details>`"] {
            check("代码示例保留原文", details(example).isEmpty)
        }
        check("流式未闭合仍可收起证据", details("<details>\n<summary>证据</summary>\n尚在生成").first?.body.contains("尚在生成") == true)
        check("流式标题半截不显示 summary 标签", details("<details><summary>发布证").first?.summary == "发布证")
        check("CRLF 的折叠块可识别", details(source.replacingOccurrences(of: "\n", with: "\r\n")).count == 1)
        for end in source.indices { _ = AgentMarkdown.parse(String(source[..<end])) }
        check("所有流式前缀都能完成解析", true)
        let built = AgentProse.build(parsed, style: MarkdownDocumentView.style, tables: true)
        check("文件预览保留内容且不露标签", built.text.string.contains("证据正文") && !built.text.string.contains("<details>") && !built.text.string.contains("<summary>"))

        let directory = ProcessInfo.processInfo.environment["TEXO_DETAILS_SHOTS"] ?? "/tmp/texo-details-shots"
        try! FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let imageURL = URL(fileURLWithPath: directory).appendingPathComponent("evidence.png")
        let image = NSImage(size: NSSize(width: 560, height: 180))
        image.lockFocus()
        NSColor(calibratedRed: 0.06, green: 0.08, blue: 0.12, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: 560, height: 180).fill()
        ("✓ 发布证据 · 构建 #44" as NSString).draw(at: NSPoint(x: 24, y: 122), withAttributes: [.font: NSFont.systemFont(ofSize: 24), .foregroundColor: NSColor.white])
        ("双入口摘流已完成，点击图片查看原图。" as NSString).draw(at: NSPoint(x: 24, y: 76), withAttributes: [.font: NSFont.systemFont(ofSize: 16), .foregroundColor: NSColor.lightGray])
        image.unlockFocus()
        try! NSBitmapImageRep(data: image.tiffRepresentation!)!.representation(using: .png, properties: [:])!.write(to: imageURL)
        let body = "- 6 台 Job、24 个 Worker 已全部更新。\n- API 尚未更新，旧请求无法排空。\n\n<details>\n<summary>发布和双入口摘流证据</summary>\n\n证据正文，仅在展开时显示。\n\n![Jenkins](<\(imageURL.path)>)\n![应用入口](<\(imageURL.path)>)\n![数据入口](<\(imageURL.path)>)\n\n</details>\n\n请允许受控重启后继续上线。"
        let width = Double(ProcessInfo.processInfo.environment["TEXO_SHOT_WIDTH"] ?? "760") ?? 760
        let window = ProbeSupport.OffscreenWindow(contentRect: NSRect(x: -10000, y: -10000, width: width, height: 1000), styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let model = AgentStreamModel(probeSessionID: "markdown-details")
        defer { model.detach() }
        func emit(_ seq: Int, _ text: String) {
            model.ingestForProbe(String(decoding: try! JSONSerialization.data(withJSONObject: ["type":"assistant_message", "seq":seq, "item":"details", "text":text]), as: UTF8.self))
        }
        emit(1, body)
        let row = model.rows.first!
        let text = NSTextView(usingTextLayoutManager: true)
        let keeper = TranscriptTextView.Keeper()
        keeper.text = text; keeper.model = model
        defer { keeper.stop() }
        func renderText() { keeper.apply(rows: model.rows, revision: model.revision, expanded: .init(), bodySize: 14, foreground: .white) }
        func link(_ title: String) -> (URL, Int)? {
            guard let storage = text.textStorage else { return nil }
            var result: (URL, Int)?
            storage.enumerateAttribute(.link, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
                if let url = value as? URL, url.scheme == "texo-markdown-details", storage.attributedSubstring(from: range).string.contains(title) { result = (url, range.location) }
            }
            return result
        }
        renderText()
        check("TextKit 默认只显示证据标题", text.string.contains("发布和双入口摘流证据") && !text.string.contains("证据正文") && !text.string.contains("<details>"))
        if let (url, position) = link("发布和双入口") {
            _ = keeper.textView(text, clickedOnLink: url, at: position)
            check("TextKit 点击标题展开正文", text.string.contains("证据正文"))
            emit(2, body + "\n流式追加正文")
            renderText()
            check("TextKit 后续流式内容不收回展开块", text.string.contains("证据正文") && text.string.contains("流式追加正文"))
            let deadline = Date().addingTimeInterval(5)
            var attachments = 0
            while Date() < deadline {
                ProbeSupport.settle(0.05)
                attachments = 0
                text.textStorage?.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.textStorage?.length ?? 0)) { value, _, _ in
                    if value is AgentMarkdownImageAttachment { attachments += 1 }
                }
                if attachments == 3 { break }
            }
            check("TextKit 展开后加载三张图片", attachments == 3)
            if let (url, position) = link("发布和双入口") {
                _ = keeper.textView(text, clickedOnLink: url, at: position)
                check("TextKit 再次点击收起正文与图片", !text.string.contains("证据正文") && !text.string.contains("\u{fffc}"))
            }
        } else { check("TextKit 标题可以点击", false) }

        var host: NSHostingView<AnyView>!
        func mount(_ source: String) {
            host = NSHostingView(rootView: AnyView(AgentMarkdownView(text: source, bodySize: 14, lineSpacing: 4,
                foreground: .white, imageDirectory: directory, detailsState: model.markdownDetailsState,
                detailsPrefix: "\(row.id)/body")
                .padding(20).frame(width: width, height: 1000, alignment: .topLeading)
                .background(Color(red: 0.09, green: 0.1, blue: 0.11)).preferredColorScheme(.dark)))
            window.contentView = host; window.makeKeyAndOrderFront(nil)
            ProbeSupport.settle(0.3); host.layoutSubtreeIfNeeded()
        }
        func prose(_ view: NSView) -> String {
            if let text = view as? AgentProseTextView { return text.string }
            return view.subviews.map(prose).joined(separator: "\n")
        }
        func shot(_ name: String) {
            host.layoutSubtreeIfNeeded()
            if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: rep)
                try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
            }
        }
        mount(body)
        check("普通对话默认隐藏证据正文且不露标签", !prose(host).contains("证据正文") && !prose(host).contains("<details>"))
        shot("collapsed")
        func textViews(_ view: NSView) -> [AgentProseTextView] {
            if let text = view as? AgentProseTextView { return [text] }
            return view.subviews.flatMap(textViews)
        }
        func clickTitle() -> Bool {
            guard let first = textViews(host).first else { return false }
            let rect = first.convert(first.bounds, to: host)
            let y = host.isFlipped ? rect.maxY + AgentContentSpacing.component + 8
                : rect.minY - AgentContentSpacing.component - 8
            let local = NSPoint(x: 48, y: y)
            print("标题点击：正文 \(rect)，落点 \(local)，命中 \(String(describing: host.hitTest(local)))")
            let point = host.convert(local, to: nil)
            func event(_ type: NSEvent.EventType) -> NSEvent {
                NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)!
            }
            window.sendEvent(event(.leftMouseDown))
            window.sendEvent(event(.leftMouseUp))
            ProbeSupport.settle(0.2)
            return true
        }
        if clickTitle() {
            ProbeSupport.settle(0.3)
            check("普通对话点击后展开正文", prose(host).contains("证据正文"))
            ProbeSupport.settle(0.5); shot("expanded")
            mount(body + "\n流式追加正文")
            check("切换会话和后续更新保留展开状态", prose(host).contains("证据正文") && prose(host).contains("流式追加正文"))
            if clickTitle() {
                check("普通对话再次点击收起", !prose(host).contains("证据正文"))
            }
        } else { check("普通对话存在可点击的折叠标题", false) }
        let nestedBody = "<details open><summary>外层</summary>\n<details><summary>内层</summary>内层正文</details>\n外层正文\n</details>"
        mount(nestedBody)
        check("默认展开的外层保留内层独立收起", prose(host).contains("外层正文") && !prose(host).contains("内层正文"))
        print("截图：\(directory)")
        return ok
    }
}
