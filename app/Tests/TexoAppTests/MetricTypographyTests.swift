import AppKit
import Testing
@testable import TexoApp

struct MetricTypographyTests {
    @MainActor @Test func reusedNoticeRestoresProseFont() throws {
        let view = NativeSelectableTextView()
        let text = "第 12 代"
        // TextKit resolves CJK glyphs through a fallback font. Inspect the actual digit run.
        let digitIndex = (text as NSString).range(of: "12").location
        func configure(metrics: Bool) throws -> NSFont {
            view.configure(text: text, size: 12, weight: .medium, tabularDigits: metrics,
                           color: .labelColor, width: 200)
            return try #require(view.textStorage?.attribute(.font, at: digitIndex, effectiveRange: nil) as? NSFont)
        }
        let original = try configure(metrics: false)
        let numeric = try configure(metrics: true)
        #expect(numeric == MetricTypography.font(size: 12, weight: .medium))
        #expect(try configure(metrics: false) == original)
    }

    @Test func metricsUseEqualDigitAdvances() {
        for size in [CGFloat(10), NSFont.systemFontSize] {
            let font = MetricTypography.font(size: size)
            let widths = (0...9).map { (String($0) as NSString).size(withAttributes: [.font: font]).width }
            #expect(Set(widths).count == 1)
            let label = NSAttributedString(MetricTypography.label("第 12 代", size: size))
            #expect(label.attribute(.font, at: 0, effectiveRange: nil) as? NSFont == font)
        }
    }
}

@MainActor
struct ExternalToolDetailsTests {
    @Test func recordedArgumentsRemainVisibleInExpandedDetails() throws {
        let transcript = AgentTranscriptModel()
        let name = "mcp__google_drive__list_files"
        transcript.requestTool(["call_id": "list", "name": name,
                                "arguments": ["path": "docs", "limit": 5]], sequence: 1, sessionBoundary: 0)
        let call = try #require(transcript.messages.first?.tool)
        #expect(call.name == name)
        #expect(transcript.rawToolArguments(callID: "list", name: name) == call.rawArguments)
        #expect(transcript.rawToolArguments(callID: "different", name: name) == nil)
        let arguments = try #require(call.rawArguments)
        let detail = TranscriptRowSnapshot.ToolCall(id: 1, name: name, summary: call.summary,
            summaryPreview: "docs", phase: call.phase, output: "已找到文件", expanded: true, rawArguments: arguments)
        #expect(detail.hasDetail && detail.detail.contains(name))
        let decoded = try #require(JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any])
        #expect(decoded["path"] as? String == "docs")
        #expect(decoded["limit"] as? Int == 5)
        #expect(detail.detail.contains("已找到文件"))
    }
}
