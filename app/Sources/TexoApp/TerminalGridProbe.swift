import AppKit
import Foundation
import GhosttyTerminal
import SwiftUI

///
/// ```sh
/// TEXO_PROBE=grid app/.build/debug/Context
/// ```
///
///
///
///
///
enum TerminalGridProbe {
    private static let windowSize = NSSize(width: 900, height: 600)

    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }

        guard let binary = ProbeSupport.locate("texo-session") else {
            print("· 跳过「终端的格子」：找不到 texo-session，先 cargo build")
            return true
        }
        let root = ProbeSupport.claimProbeRoot(setEnv: false)
        defer { ProbeSupport.releaseProbeRoot(root) }

        let ready = root.appendingPathComponent("ready-grid").path
        guard let host = ProbeSupport.spawnSession(
            binary: binary, root: root, id: "grid", cols: 80, rows: 24,
            script: "printf 'GRID\\n'; : > '\(ready)'; exec /bin/sh -i", ready: ready
        ), let session = ProbeSupport.fakeSession(
            id: "grid", socket: host.socket, pid: host.pid
        ) else {
            print("✗ 起不来 texo-session")
            return false
        }
        defer { host.process.terminate() }

        let pane = TerminalPane(session: session)
        defer { pane.detach() }
        let window = NSWindow(
            contentRect: NSRect(origin: CGPoint(x: -10_000, y: -10_000), size: windowSize),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = NSHostingView(
            rootView: TerminalPaneView(pane: pane, isVisible: true, isFocused: true)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        )
        window.makeKeyAndOrderFront(nil)
        _ = ProbeSupport.waitFor(timeout: 10) { (pane.viewportText ?? "").contains("GRID") }
        _ = ProbeSupport.waitFor(timeout: 5) { pane.state.surfaceSize != nil }
        ProbeSupport.settle(0.5)

        guard let size = pane.state.surfaceSize else {
            print("✗ surface 没报尺寸，量不了")
            return false
        }
        let scale = window.backingScaleFactor
        let cellW = CGFloat(size.cellWidthPixels) / scale
        let cellH = CGFloat(size.cellHeightPixels) / scale
        print(String(
            format: "── 终端：%d×%d 格，一格 %d×%d 像素 ÷ %.0fx = %.3f×%.3f 点",
            size.columns, size.rows, size.cellWidthPixels, size.cellHeightPixels,
            scale, cellW, cellH
        ))

        let style = AgentPaneStyle.current
        let body = style.typeface.nsFont(size: style.bodySize)
        let lineHeight = NSLayoutManager().defaultLineHeight(for: body) + style.lineSpacing
        print(String(
            format: "── 面板：%@ %.0f 号，一行 %.3f 点（行距 %.0f），列宽 %.0f 点",
            body.fontName, body.pointSize, lineHeight, style.lineSpacing, style.columnWidth
        ))

        check(
            abs(TerminalFont.cellWidth - cellW) < 0.01 && abs(TerminalFont.cellHeight - cellH) < 0.01,
            "写死的格子尺寸还是 libghostty 报的那个",
            "常量 \(TerminalFont.cellWidth)×\(TerminalFont.cellHeight) vs 实测 \(cellW)×\(cellH)"
        )
        check(
            style.typeface.cell == nil,
            "面板不排字符格（散文排版）",
            "typeface 交出了格宽 \(style.typeface.cell.map(String.init) ?? "nil")"
        )
        check(
            body.fontName.caseInsensitiveCompare(TerminalFont.family) != .orderedSame,
            "面板正文是系统字体，不是终端那一族",
            "面板正文是 \(body.fontName)"
        )

        check(AgentGrid.cells("中") == 2, "汉字两格")
        check(AgentGrid.cells("，") == 2, "全角标点两格")
        check(AgentGrid.cells("a") == 1, "西文一格")
        check(AgentGrid.cells("✓") == 1, "✓ 一格（终端把 Ambiguous 算一格，算两格整行都会错开）")
        check(AgentGrid.cells("→") == 1, "→ 一格")
        check(AgentGrid.cells("😀") == 2, "emoji 两格")

        let sample = "中文 abc，✓ 了"
        let gridFont = TerminalFont.nsFont()
        let cellsWanted = sample.unicodeScalars.map { AgentGrid.cells($0) }.reduce(0, +)
        let gridded = NSMutableAttributedString()
        AgentGrid.append(
            sample, to: gridded, font: gridFont, cell: cellW,
            attributes: [.foregroundColor: NSColor.white]
        )
        let drawn = gridded.size().width
        check(
            abs(drawn - cellsWanted * cellW) < 0.05,
            String(format: "「%@」画出来正好 %.0f 格（%.2f 点）", sample, cellsWanted, drawn),
            String(format: "画出来 %.2f 点，%0.f 格该是 %.2f 点", drawn, cellsWanted, cellsWanted * cellW)
        )
        print(String(
            format: "· 段数：%d 段（逐字挂属性会是 %d 段）",
            AgentGrid.runs(sample, font: gridFont, cell: cellW).count, sample.unicodeScalars.count
        ))

        //
        let natural = NSAttributedString(string: sample, attributes: [.font: body])
        let panePlain = NSAttributedString(style.gridded(sample))
        var paneKerns: [CGFloat] = []
        panePlain.enumerateAttribute(
            .kern, in: NSRange(location: 0, length: panePlain.length)
        ) { value, _, _ in
            paneKerns.append(value as? CGFloat ?? 0)
        }
        check(
            paneKerns.allSatisfy { $0 == 0 },
            "面板的字身上没有补格子的 kern",
            "\(paneKerns.filter { $0 != 0 }.count) 段还挂着 kern"
        )

        let composer = NSWindow(
            contentRect: NSRect(origin: CGPoint(x: -10_000, y: -10_000),
                                size: NSSize(width: 420, height: 80)),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        let draft = Draft(text: sample)
        composer.contentView = NSHostingView(
            rootView: ChatInputHarness(draft: draft, style: style)
        )
        composer.makeKeyAndOrderFront(nil)
        ProbeSupport.settle(0.4)
        if let field = textView(in: composer), let storage = field.textStorage {
            let kerns = (0 ..< storage.length).map { i -> CGFloat in
                storage.attribute(.kern, at: i, effectiveRange: nil) as? CGFloat ?? 0
            }
            check(
                kerns.allSatisfy { $0 == 0 },
                "输入框里的字没有被补 kern",
                "\(kerns.filter { $0 != 0 }.count) 个字身上还挂着格子的 kern"
            )
            check(
                abs(storage.size().width - natural.size().width) < 0.01,
                String(format: "框里那一行就是字体的自然宽度（%.2f 点）", storage.size().width),
                "框 \(storage.size().width) vs 自然 \(natural.size().width)"
            )
        } else {
            check(false, "输入框里那一行和对话里一样宽", "窗口里找不到那只 NSTextView")
        }
        return ok
    }

    @MainActor
    private static func textView(in window: NSWindow) -> NSTextView? {
        func search(_ view: NSView) -> NSTextView? {
            if let found = view as? NSTextView { return found }
            for sub in view.subviews { if let found = search(sub) { return found } }
            return nil
        }
        return window.contentView.flatMap(search)
    }
}

@MainActor
private final class Draft: ObservableObject {
    @Published var text: String
    init(text: String) { self.text = text }
}

private struct ChatInputHarness: View {
    @ObservedObject var draft: Draft
    let style: AgentPaneStyle

    var body: some View {
        ChatInput(
            text: $draft.text, placeholder: "说点什么", onSubmit: {},
            fontSize: style.bodySize, typeface: style.typeface
        )
        .frame(width: 400, height: 60)
    }
}
