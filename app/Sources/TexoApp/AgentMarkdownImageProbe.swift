import AppKit
import TexoCore
import CoreImage
import SwiftUI

enum AgentMarkdownImageProbe {
    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ name: String, _ value: Bool) {
            print("\(value ? "✓" : "✗") \(name)")
            ok = ok && value
        }
        func images(_ text: String) -> Int {
            AgentMarkdown.parse(text).filter { if case .image = $0 { true } else { false } }.count
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("texo-markdown-image-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file: URL
        if let sample = ProcessInfo.processInfo.environment["TEXO_MARKDOWN_IMAGE_SAMPLE"] {
            file = URL(fileURLWithPath: sample)
        } else {
            file = root.appendingPathComponent("二维码.png")
            let filter = CIFilter(name: "CIQRCodeGenerator")!
            filter.setValue(Data("https://example.com/texo-image-test".utf8), forKey: "inputMessage")
            let qr = filter.outputImage!.transformed(by: CGAffineTransform(scaleX: 6, y: 6))
            let cg = CIContext().createCGImage(qr, from: qr.extent)!
            let canvas = CGContext(data: nil, width: cg.width + 40, height: cg.height + 40,
                                   bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            canvas.setFillColor(CGColor(gray: 1, alpha: 1))
            canvas.fill(CGRect(x: 0, y: 0, width: canvas.width, height: canvas.height))
            canvas.draw(cg, in: CGRect(x: 20, y: 20, width: cg.width, height: cg.height))
            try! NSBitmapImageRep(cgImage: canvas.makeImage()!).representation(using: .png, properties: [:])!.write(to: file)
        }
        let markdown = "![飞书授权二维码](<\(file.path)>)"
        check("相邻正文分出一个图片块", images("前文\n\(markdown)\n后文") == 1)
        check("多张图片各自分块", images(markdown + "\n" + markdown) == 2)
        for source in ["```\n\(markdown)\n```", "~~~\n\(markdown)\n~~~", "`\(markdown)`",
                       "    \(markdown)", String(markdown.dropLast())] {
            check("代码与流式半截保留正文", images(source) == 0)
        }
        let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: CIContext(), options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])!
        func decoded(_ image: CIImage) -> [String] {
            detector.features(in: image).compactMap { ($0 as? CIQRCodeFeature)?.messageString }
        }
        let wanted = decoded(CIImage(contentsOf: file)!)
        check("样本是一张可识别的二维码", wanted.count == 1)

        let model = AgentStreamModel(probeSessionID: "markdown-qr")
        defer { model.detach() }
        func emit(_ event: [String: Any]) {
            model.ingestForProbe(String(decoding: try! JSONSerialization.data(withJSONObject: event), as: UTF8.self))
        }
        emit(["type":"session_started", "seq":1, "agent":"codex", "cwd":root.path, "capabilities":["prompt", "images"]])
        emit(["type":"assistant_message", "seq":2, "item":"qr", "text":"已完成：\n\n- 构建与正式发布成功\n- 镜像和 Git tag 已核验，回归通过\n\n只剩飞书发布日志。请扫码完成授权，完成后回复“已授权”。\n\n\(markdown)"])
        let host = NSHostingView(rootView: AgentStreamView(model: model).preferredColorScheme(.dark))
        let window = ProbeSupport.OffscreenWindow(contentRect: NSRect(x: -10000, y: -10000, width: 780, height: 640),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        func snapshot() -> NSBitmapImageRep? {
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
            host.cacheDisplay(in: host.bounds, to: rep)
            return rep
        }
        var rep: NSBitmapImageRep?
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            rep = snapshot()
            if let cg = rep?.cgImage, decoded(CIImage(cgImage: cg)) == wanted { break }
        }
        check("实际 Codex 对话截图可读出同一二维码", rep?.cgImage.map { decoded(CIImage(cgImage: $0)) == wanted } ?? false)
        if rep?.cgImage.map({ decoded(CIImage(cgImage: $0)) == wanted }) != true {
            func trace(_ view: NSView, depth: Int = 0) {
                guard depth < 9 else { return }
                print("TRACE \(String(repeating: " ", count: depth))\(type(of: view)) frame=\(view.frame) bounds=\(view.bounds)")
                if let table = view as? NSTableView {
                    for row in 0..<table.numberOfRows { print("TRACE native row \(row) rect=\(table.rect(ofRow: row))") }
                }
                view.subviews.forEach { trace($0, depth: depth + 1) }
            }
            trace(host)
        }
        if let path = ProcessInfo.processInfo.environment["TEXO_SHOT"],
           let png = rep?.representation(using: .png, properties: [:]) {
            try! png.write(to: URL(fileURLWithPath: path))
            print("截图：\(path)")
        }
        if ProcessInfo.processInfo.environment["TEXO_TRANSCRIPT"] == "textkit" {
            func texts(_ view: NSView) -> [NSTextView] {
                (view as? NSTextView).map { [$0] } ?? view.subviews.flatMap(texts)
            }
            if let text = texts(host).first, let storage = text.textStorage {
                var location: Int?
                storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
                    if value is AgentMarkdownImageAttachment { location = range.location }
                }
                check("TextKit 实际插入图片附件", location != nil)
                if let location, let keeper = text.delegate as? TranscriptTextView.Keeper {
                    var opened: AgentImagePreviewItem?
                    keeper.onOpenImage = { opened = $0 }
                    _ = keeper.textView(text, clickedOnLink: file, at: location)
                    check("点击图片打开对应放大预览", opened?.name == "飞书授权二维码" && (opened?.image.size.width ?? 0) > 0)
                    let attachment = storage.attribute(.attachment, at: location, effectiveRange: nil) as! AgentMarkdownImageAttachment
                    let bounds = attachment.attachmentBounds(for: text.textContainer,
                        proposedLineFragment: NSRect(x: 0, y: 0, width: 140, height: 20), glyphPosition: .zero, characterIndex: location)
                    check("窄列中图片按比例缩小", bounds.width <= 140 && bounds.height > 0)
                }
            } else { check("TextKit 对话已创建", false) }
        }
        return ok
    }
}
