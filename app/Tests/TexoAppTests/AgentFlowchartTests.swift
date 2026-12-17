import AppKit
import Testing
@testable import TexoApp

@Suite("Mermaid flowcharts in assistant messages")
struct AgentFlowchartTests {
    private let chain = """
    flowchart LR
        A[SDK] --> B[track-service]
        B --> C[OSS]
        C --> D[data-service]
        D --> E[MongoDB]
        E --> F[报告接口]
    """

    @Test func completeFencesOnly() throws {
        let prefix = "前文\n\n```mermaid\n" + chain
        #expect(AgentMarkdown.parse(prefix) == [.paragraph("前文"), .code(chain)])
        let chart = try #require(AgentFlowchart.parse(chain))
        #expect(chart.labels == ["SDK", "track-service", "OSS", "data-service", "MongoDB", "报告接口"])
        #expect(chart.layers == [[0], [1], [2], [3], [4], [5]])
        #expect(chart.edges.count == 5)
        #expect(AgentMarkdown.parse(prefix + "\n```\n\n下文") ==
                [.paragraph("前文"), .flowchart(chain, chart), .paragraph("下文")])
        for tag in ["", "MERMAID", " mermaid "] {
            #expect(AgentMarkdown.parse("~~~\(tag)\n\(chain)\n~~~") == [.flowchart(chain, chart)])
        }
        #expect(AgentMarkdown.parse("```text\n\(chain)\n```") == [.code(chain)])
    }

    @Test func unsupportedAndIncompleteDiagramsRemainCode() {
        for body in ["sequenceDiagram\nA->>B: hello", "flowchart LR\nA -->", "graph LR;A-->B;B-->A",
                     "graph LR;A-->B-->C;A-->C", "graph LR;A-->B;click A callback",
                     "graph TD;A-->B[broken", "graph LR;A-->B;B-->|label|C",
                     "graph LR;" + (0...64).map(String.init).joined(separator: "-->")] {
            #expect(AgentMarkdown.parse("```mermaid\n\(body)\n```") == [.code(body)])
        }
    }

    @MainActor @Test func branchesDirectionsAndWidths() throws {
        for direction in ["LR", "RL", "TB", "TD", "BT"] {
            let chart = try #require(AgentFlowchart.parse("""
            %% comment
            graph \(direction); X-1-->Y["中文 分支"]-->Z
            X-1-->W-->Z[Done]
            """))
            #expect(chart.labels == ["X-1", "中文 分支", "Done", "W"])
            #expect(chart.layers == [[0], [1, 3], [2]])
            let layout = FlowchartLayout(chart, width: 360)
            for (i, box) in layout.frames.enumerated() {
                #expect(NSRect(origin: .zero, size: layout.canvas).contains(box))
                for other in layout.frames.dropFirst(i + 1) { #expect(!other.intersects(box)) }
            }
            let first = layout.frames[0], last = layout.frames[2]
            switch direction {
            case "LR": #expect(first.maxX < last.minX)
            case "RL": #expect(first.minX > last.maxX)
            case "BT": #expect(first.minY > last.maxY)
            default: #expect(first.maxY < last.minY)
            }
        }
    }

    @MainActor @Test func nativeLayoutCopyAndReuse() throws {
        let source = "```mermaid\n\(chain)\n```"
        let view = NativeMarkdownContainerView(frame: .zero)
        let style = AgentProseStyle(bodySize: MacType.body, lineSpacing: 4, blockSpacing: 8, itemSpacing: 4,
                                    foreground: AppTheme.text, strongWeight: nil, typeface: .system)
        let config = NativeMarkdownConfiguration(proseStyle: style)
        let state = AgentMarkdownDetailsState()
        for width: CGFloat in [712, 320, 712] {
            let measured = NativeMarkdownContainerView.measureHeight(text: source, config: config,
                                                                    detailsState: state, width: width)
            let mounted = view.configure(text: source, config: config, detailsState: state, openURL: { _ in }, width: width)
            #expect(measured == mounted)
            let diagram = try #require(view.subviews.first as? NativeFlowchartView)
            let scroll = try #require(diagram.subviews.compactMap { $0 as? NSScrollView }.first)
            #expect(scroll.hasHorizontalScroller == (width == 320))
            let copy = try #require(diagram.subviews.compactMap { $0 as? AgentCodeCopyButton }.first)
            #expect(copy.code == chain)
            if width == 320 {
                let document = try #require(scroll.documentView)
                document.scroll(NSPoint(x: document.bounds.width - scroll.contentSize.width, y: 0))
                #expect(scroll.documentVisibleRect.maxX >= document.bounds.maxX)
                let board = NSPasteboard.withUniqueName()
                defer { board.releaseGlobally() }
                copy.pasteboard = board
                copy.performClick(nil)
                #expect(board.string(forType: .string) == chain)
            } else {
                #expect(scroll.documentVisibleRect.minX == 0)
            }
        }
        view.configure(text: source + "\n" + source, config: config, detailsState: state, openURL: { _ in }, width: 360)
        #expect(view.subviews.compactMap { $0 as? NativeFlowchartView }.count == 2)
        view.configure(text: "ordinary", config: config, detailsState: state, openURL: { _ in }, width: 360)
        #expect(!view.subviews.contains { $0 is NativeFlowchartView })
    }
}
