import Testing
@testable import TexoApp

@Suite("Markdown list indented code fences")
struct AgentMarkdownListFenceTests {
    @Test func orderedListWithIndentedCodeFenceAndHashComments() {
        let source = """
        1. 日常内部快速迭代验证：
           ```sh
           ./release.sh native   # 极速构建
           ./release.sh android  # 构建签名
           ```
        2. 确认稳定后同步 GitHub 并正式对外发布：
           ```sh
           ./release.sh external --version v0.1.0 --dry-run

           ./release.sh external --version v0.1.0
           ```
        """

        let blocks = AgentMarkdown.parse(source)
        #expect(blocks == [
            .ordered(start: 1, ["日常内部快速迭代验证："]),
            .code("./release.sh native   # 极速构建\n./release.sh android  # 构建签名"),
            .ordered(start: 2, ["确认稳定后同步 GitHub 并正式对外发布："]),
            .code("""
            ./release.sh external --version v0.1.0 --dry-run

            ./release.sh external --version v0.1.0
            """)
        ])
    }

    @Test func bulletListContinuationStopsAtIndentedFenceAndPreservesInnerIndent() {
        let source = """
        - 第一条说明
          补充说明行
          ```swift
          if ok {
              run()
          }
          ```
        - 第二条说明
        """

        let blocks = AgentMarkdown.parse(source)
        #expect(blocks == [
            .bullets(["第一条说明\n补充说明行"]),
            .code("if ok {\n    run()\n}"),
            .bullets(["第二条说明"])
        ])
    }

    @Test func incrementalParseAcrossListAndFenceBoundary() {
        let prefix = """
        1. 第一步：准备发布环境与检查清单，确保工作区干净且同步远端最新提交
           ```sh
           ./sync.sh --pull
        """
        let full = prefix + "\n   ./release.sh native\n   ```\n2. 第二步：核验结果"

        _ = AgentMarkdown.parse(prefix)
        let blocks = AgentMarkdown.parse(full)
        #expect(blocks == [
            .ordered(start: 1, ["第一步：准备发布环境与检查清单，确保工作区干净且同步远端最新提交"]),
            .code("./sync.sh --pull\n./release.sh native"),
            .ordered(start: 2, ["第二步：核验结果"])
        ])
    }
}
