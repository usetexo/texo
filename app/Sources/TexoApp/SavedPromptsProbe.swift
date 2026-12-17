import AppKit
import TexoCore
import SwiftUI

enum SavedPromptsProbe {
    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ passed: Bool, _ label: String) {
            print("\(passed ? "✓" : "✗") \(label)")
            ok = passed && ok
        }
        let root = ProbeSupport.claimProbeRoot("saved-prompts")
        defer { ProbeSupport.releaseProbeRoot(root) }
        let url = root.appendingPathComponent("library/saved-prompts.json")
        let library = SavedPromptLibrary(url: url)
        let first = SavedPromptsViewModel(library: library)
        let second = SavedPromptsViewModel(library: library)
        let composer = AgentComposerViewModel()
        composer.draft = "检查改动\n先报告问题，再修改。"
        first.create(from: composer.draft)
        check(first.editing && first.text == composer.draft && first.title.isEmpty && first.canSave, "保存草稿预填完整多行文本，名称可留空")
        check(first.save() && first.rows.count == 1 && second.rows == first.rows && first.rows.first?.title == "检查改动" && first.rows.first?.heading == nil,
              "不填名称也可保存，各窗口自动显示内容开头")
        guard let id = first.rows.first?.id else { return false }
        check(composer.draft == "检查改动\n先报告问题，再修改。", "保存不清空会话草稿")
        check(SavedPromptLibrary(url: url).prompts.count == 1, "重建 Model 后恢复本机保存内容")
        second.query = "先报告"
        check(second.rows.count == 1, "按内容搜索")
        second.query = "不匹配"
        check(second.rows.isEmpty && first.rows.count == 1, "搜索状态按窗口隔离")
        second.query = ""
        second.edit(id)
        check(second.title == "检查改动" && !second.showsName, "自动名称不重复展示，编辑内容时保留既有名称")
        second.title = "检查与测试"
        second.text = "先检查\n再运行相关测试"
        check(second.save() && first.rows.first?.title == "检查与测试" && first.rows.first?.heading == "检查与测试", "编辑保存同步到另一窗口并保留自定义名称")
        composer.draft = first.appending(id, to: "已有交代") ?? "已有交代"
        check(composer.draft == "已有交代\n\n先检查\n再运行相关测试", "选用保留已有草稿并追加")
        check(snapshot(first, composer: composer, path: "library"), "常用 prompt 列表原生布局")
        first.edit(id)
        first.text = String(repeating: "很长的多行指令：检查代码、验证行为。\n", count: 60)
        check(snapshot(first, composer: composer, path: "editor"), "长文本编辑保持固定高度可滚动")
        do {
            let bytes = try Data(contentsOf: url)
            try FileManager.default.removeItem(at: url.deletingLastPathComponent())
            try Data("blocked".utf8).write(to: url.deletingLastPathComponent())
            let draft = first.text
            check(!first.save() && first.editing && first.text == draft, "保存失败保留编辑器和全部内容")
            check(first.feedbackError != nil && second.feedbackError == nil, "失败归属发起窗口")
            first.delete(id)
            check(first.rows.count == 1 && first.feedbackError?.contains(L10n.tr("Prompt was not deleted. Try again.\n%@", "")) == true, "删除失败保留原 prompt，独立错误共存")
            try FileManager.default.removeItem(at: url.deletingLastPathComponent())
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: url)
            check(first.save() && first.feedbackError?.contains(L10n.tr("Prompt was not saved. Keep the text and try again.\n%@", "")) == false && first.feedbackError?.contains(L10n.tr("Prompt was not deleted. Try again.\n%@", "")) == true,
                  "保存成功只清除对应来源错误")
            second.edit(id)
            first.delete(id)
            check(first.rows.isEmpty && second.rows.isEmpty && first.feedbackError == nil, "删除成功同步各窗口并清除对应错误")
            check(!second.save() && second.editing && second.feedbackError != nil, "另一窗口迟到编辑不能复活已删除条目")
            first.create(from: "\n \t")
            check(!first.canSave && !first.save(), "空白 prompt 不能保存")
        } catch { check(false, "文件故障恢复：\(error)") }
        do {
            let fixed = [SavedPrompt(title: "代码审查", text: "请审查这次改动，列出风险。"),
                         SavedPrompt(title: "写测试", text: "给这段代码补单测。")]
            let completion = SlashPromptCompletion(prompts: { fixed })
            let anchorWindow = NSWindow(contentRect: NSRect(x: -9000, y: -9000, width: 400, height: 80),
                                        styleMask: [.titled], backing: .buffered, defer: false)
            let anchor = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 40))
            anchorWindow.contentView?.addSubview(anchor)
            anchorWindow.orderFront(nil)
            defer { completion.hide(); anchorWindow.orderOut(nil) }
            completion.update(draft: "/", anchor: anchor)
            check(completion.isVisible && completion.matches.count == 2, "敲「/」弹出全部常用指令")
            completion.update(draft: "/测试", anchor: anchor)
            check(completion.matches.map(\.title) == ["写测试"], "「/」后面的字按标题和正文过滤")
            completion.update(draft: "/compact", anchor: anchor)
            check(!completion.isVisible, "没有匹配就收起，「/compact」照原样发给 Agent")
            completion.update(draft: "/ 有空格", anchor: anchor)
            check(!completion.isVisible, "敲了空格就不再补全")
            completion.update(draft: "/", anchor: anchor)
            check(!completion.navigated, "刚弹出时没选过（回车照常发送）")
            completion.move(1)
            check(completion.navigated && completion.selected == 1, "↓ 选到下一条，之后回车是插入")
            check(completion.accept()?.text == "给这段代码补单测。" && !completion.isVisible, "插入选中那条的正文并收起")
        }
        return ok
    }

    @MainActor
    private static func snapshot(_ prompts: SavedPromptsViewModel, composer: AgentComposerViewModel, path: String) -> Bool {
        let host = NSHostingView(rootView: SavedPromptsPopover(prompts: prompts,
            draft: Binding(get: { composer.draft }, set: { composer.draft = $0 }), canEdit: true, dismiss: {})
            .foregroundStyle(AgentPaneStyle.current.foreground).tint(AgentPaneStyle.current.primary)
            .preferredColorScheme(.dark))
        let initialSize = host.fittingSize
        let window = ProbeSupport.OffscreenWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: initialSize.width, height: initialSize.height),
                                                  styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.orderFront(nil)
        ProbeSupport.settle(0.2)
        window.setContentSize(host.fittingSize)
        host.layoutSubtreeIfNeeded()
        ProbeSupport.settle(0.1)
        let size = host.fittingSize
        defer { window.orderOut(nil) }
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return false }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let directory = ProcessInfo.processInfo.environment["TEXO_PROMPTS_SHOTS"] ?? NSTemporaryDirectory()
        let url = URL(fileURLWithPath: directory).appendingPathComponent("saved-prompts-\(path).png")
        guard let data = bitmap.representation(using: .png, properties: [:]) else { return false }
        do { try data.write(to: url) } catch { return false }
        print("prompt screenshot: \(url.path) \(size)")
        return size.width <= 400 && size.height < (path == "library" ? 280 : 480)
    }
}
