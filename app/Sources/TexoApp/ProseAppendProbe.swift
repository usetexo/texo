import AppKit

/// Tail paragraph spacing and Markdown completion must not replace unchanged
/// earlier text, disturb selection or split an extended grapheme cluster.
enum ProseAppendProbe {
    @MainActor static func run() -> Bool {
        var ok = true
        func check(_ value: Bool, _ label: String) { print("\(value ? "PASS" : "FAIL") \(label)"); ok = value && ok }
        let text = AgentProseTextView()
        text.isVerticallyResizable = false
        let style = MarkdownDocumentView.style
        func built(_ source: String) -> AgentProse.Built { AgentProse.build(AgentMarkdown.parse(source), style: style) }
        func matchesFreshRender(_ next: AgentProse.Built) -> Bool {
            let fresh = AgentProseTextView()
            fresh.isVerticallyResizable = false
            fresh.apply(next)
            let actualSize = text.measure(width: 480)
            let freshSize = fresh.measure(width: 480)
            // NSTextStorage substitutes real fallback fonts for Chinese during
            // attribute fixing. Compare complete renderings, not raw input fonts.
            return text.string == next.text.string
                && text.textStorage?.isEqual(to: fresh.textStorage!) == true
                && abs(actualSize.height - freshSize.height) < 0.5
        }
        var source = (0..<100).map { "已完成的稳定段落 \($0)，包含中文和 English。" }.joined(separator: "\n\n")
        text.apply(built(source)); text.setSelectedRange(NSRange(location: 0, length: 5))
        let before = text.replacedUTF16Count
        let start = ProcessInfo.processInfo.systemUptime
        for i in 0..<40 {
            source += "\n\n新增片段 \(i)。"
            text.apply(built(source))
            text.frame = NSRect(x: 0, y: 0, width: 480, height: text.measure(width: 480).height)
            text.layoutSubtreeIfNeeded()
        }
        let replaced = text.replacedUTF16Count - before
        let optimized = ProcessInfo.processInfo.environment["TEXO_PROSE_INCREMENTAL_PREFIX"] != "0"
        check(optimized ? replaced < 1000 : replaced > 100_000,
              optimized ? "paragraph appends replace only the changed tail" : "control replaces complete old messages")
        check(matchesFreshRender(built(source)),
              "incremental paragraph text, all rendered attributes and height match a fresh render")
        check(text.selectedRange() == NSRange(location: 0, length: 5), "paragraph appends preserve the earlier selection")
        print("METRIC proseappend replacedUTF16=\(replaced) appends=40 elapsedMS=\((ProcessInfo.processInfo.systemUptime - start) * 1000)")
        let old = NSAttributedString(string: "first e")
        let combining = NSAttributedString(string: "first e\u{301}")
        let zwj = AttributedTextPrefix.count(NSAttributedString(string: "a👩🏽‍💻z"), NSAttributedString(string: "a👩🏽‍🔬z"))
        check(AttributedTextPrefix.count(old, combining) == 6 && zwj == 1,
              "suffix replacements back up over combining marks and emoji ZWJ clusters")
        let attributes = NSMutableAttributedString(string: "e\u{301}", attributes: [.foregroundColor: NSColor.red])
        let changed = NSMutableAttributedString(attributedString: attributes)
        changed.addAttribute(.foregroundColor, value: NSColor.blue, range: NSRange(location: 1, length: 1))
        check(AttributedTextPrefix.count(attributes, changed) == 0,
              "attribute-only changes inside a grapheme replace its complete cluster")
        text.apply(built("稳定开头。\n\n未闭合 **强调"))
        text.setSelectedRange(NSRange(location: 0, length: 3))
        let completed = built("稳定开头。\n\n未闭合 **强调**")
        text.apply(completed)
        check(matchesFreshRender(completed) && text.selectedRange() == NSRange(location: 0, length: 3),
              "closing Markdown reinterprets the changed tail and retains earlier selection")
        let changedStyle = NSMutableAttributedString(attributedString: completed.text)
        changedStyle.addAttribute(.foregroundColor, value: NSColor.green, range: NSRange(location: 0, length: changedStyle.length))
        check(AttributedTextPrefix.count(completed.text, changedStyle) == 0,
              "whole-message style changes still invalidate the full text")
        return ok
    }
}
