import AppKit
import TexoCore
import SwiftUI

enum AgentNativeTableProbe {
    @MainActor static func run() -> Bool {
        var ok = true
        func check(_ name: String, _ passed: Bool) {
            print("\(passed ? "PASS" : "FAIL") \(name)")
            ok = passed && ok
        }
        let view = AgentNativeTableView()
        let window = ProbeSupport.OffscreenWindow(contentRect: NSRect(x: -10000, y: -10000, width: 520, height: 700),
                                                 styleMask: [.titled], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        window.contentView = view
        window.orderFront(nil)
        let head = ["项目", "说明"]
        var rows = [["**粗体** 与 `代码`", "[链接](https://example.com)"],
                    ["短", String(repeating: "中英文 wrapping 测试。", count: 12)], ["空"]]
        var opened: URL?
        view.onOpen = { opened = $0 }
        func texts() -> [AgentProseTextView] { view.subviews.compactMap { $0 as? AgentProseTextView } }
        func labels() -> [NSTextField] { view.subviews.compactMap { $0 as? NSTextField } }
        func place(_ width: CGFloat) {
            let height = view.metrics(width: width).height
            window.setContentSize(NSSize(width: width, height: max(1, height)))
            view.frame = NSRect(x: 0, y: 0, width: width, height: height)
            view.needsLayout = true
            view.layoutSubtreeIfNeeded()
        }
        for width: CGFloat in [160, 520, 900] {
            view.configure(head: head, rows: rows, typeface: .system, scheme: .dark)
            place(width)
            check("\(width): ragged rows keep every selectable cell", texts().count == 1 && labels().count == 7 && texts().allSatisfy { $0.isSelectable && !$0.isEditable } && labels().allSatisfy { $0.isSelectable && !$0.isEditable })
            check("\(width): cell frames stay inside the table", view.subviews.allSatisfy {
                $0.frame.minX >= 0 && $0.frame.maxX <= view.bounds.maxX + 0.5
                    && $0.frame.minY >= 0 && $0.frame.maxY <= view.bounds.maxY + 0.5
            })
            check("\(width): wrapped text is not clipped", texts().allSatisfy { text in
                guard let manager = text.layoutManager, let container = text.textContainer else { return false }
                manager.ensureLayout(for: container)
                let used = manager.usedRect(for: container)
                return used.height <= text.bounds.height + 0.5 && used.width <= text.bounds.width + 0.5
            } && labels().allSatisfy { label in
                guard let cell = label.cell else { return false }
                return cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: label.bounds.width, height: 10000)).height <= label.bounds.height + 0.5
            })
            if let link = texts().first(where: { $0.built.text.string == "链接" }) {
                opened = nil
                let target = URL(string: "https://example.com")!
                check("\(width): cell links retain the app callback", link.textView(link, clickedOnLink: target, at: 0) && opened == target)
            } else { check("\(width): cell links retain the app callback", false) }
        }
        check("plain table cells use the same text rasterization as prose", labels().allSatisfy { $0 is AgentTableTextField })
        guard let selected = labels().first(where: { $0.stringValue == "短" }) else { return false }
        selected.selectText(nil)
        let editor = selected.currentEditor() as? NSTextView
        editor?.setSelectedRange(NSRange(location: 0, length: 1))
        rows.append(["新增", "最后一行"])
        view.configure(head: head, rows: rows, typeface: .system, scheme: .dark)
        place(520)
        check("stream append preserves existing cell selection", labels().contains { $0 === selected } && selected.currentEditor() === editor && editor?.selectedRange() == NSRange(location: 0, length: 1))
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let types = editor?.writablePasteboardTypes ?? []
        pasteboard.declareTypes(types, owner: nil)
        check("selected cell copies plain text", editor?.writeSelection(to: pasteboard, types: types) == true
              && pasteboard.string(forType: .string) == "短")
        check("stream append extends row geometry", view.subviews.count == 10 && labels().contains { $0.stringValue == "最后一行" })
        rows[1][0] = "短更新"
        view.configure(head: head, rows: rows, typeface: .system, scheme: .dark)
        place(520)
        check("stream update refreshes the active cell editor", selected.stringValue == "短更新"
              && (selected.currentEditor() as? NSTextView)?.string == "短更新")
        rows[1][0] = "[短](https://example.com)"
        view.configure(head: head, rows: rows, typeface: .system, scheme: .dark)
        place(520)
        check("plain cell becoming a link ends its field editor", selected.superview == nil
              && selected.currentEditor() == nil && texts().contains { $0.built.text.string == "短" })
        rows[1][0] = "短"
        view.configure(head: head, rows: rows, typeface: .system, scheme: .dark)
        place(520)
        check("link becoming plain text removes the old text view", texts().count == 1 && labels().count == 9)
        rows[0].append("第三列")
        view.configure(head: head, rows: rows, typeface: .named("Monaco"), scheme: .light)
        place(520)
        check("column and font changes rebuild bounded geometry", view.subviews.count == 15 && view.subviews.allSatisfy { $0.frame.maxX <= 520.5 })
        let style = AgentPaneStyle.current
        view.configure(head: head, rows: rows, typeface: .system, scheme: .dark,
                       strongWeight: style.strongWeight, strongForeground: style.strongForeground)
        place(520)
        if let emphasized = labels().first(where: { $0.stringValue.contains("粗体") }) {
            let range = (emphasized.stringValue as NSString).range(of: "粗体")
            let attrs = emphasized.attributedStringValue.attributes(at: range.location, effectiveRange: nil)
            let font = attrs[.font] as? NSFont
            let traits = font?.fontDescriptor.object(forKey: .traits) as? [NSFontDescriptor.TraitKey: Any]
            let weight = (traits?[.weight] as? NSNumber)?.doubleValue ?? -1
            check("table strong inherits Bold", abs(weight - Double(NSFont.Weight.bold.rawValue)) < 0.01)
            // Markdown emphasis uses the same high-contrast ink in both contrast settings.
            let ink = DesignTokens.IncreaseContrast.text
            for (name, rgb) in [(NSAppearance.Name.darkAqua, ink.0), (.aqua, ink.1)] {
                guard let appearance = NSAppearance(named: name) else { return false }
                appearance.performAsCurrentDrawingAppearance {
                    let bright = (attrs[.foregroundColor] as? NSColor)?.usingColorSpace(.sRGB)
                    check("table strong uses the emphasis color in " + name.rawValue, bright.map {
                        abs($0.redComponent * 255 - CGFloat(rgb >> 16)) < 0.5
                            && abs($0.greenComponent * 255 - CGFloat((rgb >> 8) & 255)) < 0.5
                            && abs($0.blueComponent * 255 - CGFloat(rgb & 255)) < 0.5
                    } == true)
                }
            }
            let normal = (emphasized.stringValue as NSString).range(of: "与")
            check("table emphasis color does not alter ordinary cell text",
                  emphasized.attributedStringValue.attribute(.foregroundColor, at: normal.location, effectiveRange: nil) as? NSColor == NSColor(AppTheme.mutedText))
        } else {
            check("table strong inherits Bold and the soft emphasis color", false)
        }
        view.configure(head: [], rows: [], typeface: .system, scheme: .dark)
        check("empty table releases its cells", view.subviews.isEmpty && view.metrics(width: 520).height == 0)
        return ok
    }
}
