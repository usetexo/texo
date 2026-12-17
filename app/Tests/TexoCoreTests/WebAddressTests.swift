import Foundation
import Testing

@testable import TexoCore

@Suite("地址栏")
struct WebAddressTests {
    @Test("光秃秃的域名补 https，本机地址补 http")
    func completesTheScheme() {
        #expect(WebAddress.normalize("ghostty.org") == "https://ghostty.org")
        #expect(WebAddress.normalize("  ghostty.org/docs  ") == "https://ghostty.org/docs")
        #expect(WebAddress.normalize("https://ghostty.org") == "https://ghostty.org")

        #expect(WebAddress.normalize("localhost:3000") == "http://localhost:3000")
        #expect(WebAddress.normalize("127.0.0.1:8080/x") == "http://127.0.0.1:8080/x")
    }

    @Test("Agent Markdown 的相对链接按来源会话目录打开")
    func relativePaneLinks() throws {
        let link = "./coai-context/docs/design/mac-design-language.md"
        let parsed = try AttributedString(markdown: "[Mac 设计语言](\(link))")
        let raw = try #require(parsed.runs.first?.link?.absoluteString)
        let normalized = try #require(WebAddress.normalizePaneLink(raw, directory: "/work/a%20 b"))
        let file = try #require(URL(string: normalized))
        #expect(file.isFileURL)
        #expect(file.path == "/work/a%20 b/coai-context/docs/design/mac-design-language.md")

        let other = try #require(WebAddress.normalizePaneLink("../doc/a%20b.md#L12", directory: "/srv/project/src"))
        let url = try #require(URL(string: other))
        #expect(Files.splitLocation(url.path, fragment: url.fragment)
            == FileLocation(path: "/srv/project/doc/a b.md", line: 12))
        #expect(WebAddress.normalizePaneLink("./a.md", directory: nil) == nil)
        #expect(WebAddress.normalizePaneLink("../a.md", directory: "project") == nil)
    }

    @Test("没有 ./ 前缀的 Markdown 文件链接也从来源会话打开")
    func implicitRelativePaneLinks() throws {
        let report = "reports/texo-agent-icons-29474d/preview.html"
        let parsed = try AttributedString(markdown: "[查看修改前后对比](\(report))")
        let raw = try #require(parsed.runs.first?.link?.absoluteString)
        for path in [raw, "images/light.png", "src/main.swift:42", ".work/build/log",
                     "docs/../README.md", "preview.html", "README.md", "dark.png", "Main.swift:42",
                     "summary.JSON", ".gitignore", "src/nested/no-extension"] {
            let normalized = try #require(WebAddress.normalizePaneLink(path, directory: "/srv/project"))
            let url = try #require(URL(string: normalized))
            #expect(url.isFileURL)
            #expect(url.path == (("/srv/project/" + path) as NSString).standardizingPath)
        }
        let link = try #require(WebAddress.normalizePaneLink("docs/a%20b.md#L12", directory: "/srv/a%20 b"))
        let url = try #require(URL(string: link))
        #expect(Files.splitLocation(url.path, fragment: url.fragment)
            == FileLocation(path: "/srv/a%20 b/docs/a b.md", line: 12))
        #expect(WebAddress.normalizePaneLink(raw, directory: nil) == nil)
        #expect(WebAddress.normalizePaneLink(raw, directory: "relative") == nil)
        #expect(WebAddress.normalize(raw) == "https://" + report)
    }

    @Test("会话目录不影响网址、域名和绝对路径")
    func paneLinksKeepOtherDestinations() {
        for input in ["https://example.com/./a", "example.com/docs", "localhost:3000",
                      "example.com/preview.html", "localhost/index.html", "localhost:8080/a",
                      "127.0.0.1:3000/a", "[::1]:3000/a", "host:8080/docs", "data:text/plain,foo",
                      "example.org", "about:blank", "https://localhost/x", "user@example.com/a",
                      "example.org:443", "localhost:3000", "host?next=/a/b", "LOCALHOST/a.html",
                      "/tmp/a.md", "~/a.md", "file:///tmp/a.md", "//example.com/a"] {
            #expect(WebAddress.normalizePaneLink(input, directory: "/work") == WebAddress.normalize(input))
        }
    }

    @Test("本机路径补的是 file://，不是 https")
    func localPathsBecomeFileURLs() {
        #expect(WebAddress.normalize("/Users/a/b.jpg") == "file:///Users/a/b.jpg")
        #expect(
            WebAddress.normalize("  /tmp/screenshot-461.001s.jpg  ")
                == "file:///tmp/screenshot-461.001s.jpg"
        )

        #expect(WebAddress.normalize("/tmp/a#1.jpg") == "file:///tmp/a%231.jpg")
        #expect(WebAddress.normalize("/tmp/q?x.jpg") == "file:///tmp/q%3Fx.jpg")

        #expect(
            WebAddress.normalize("/tmp/我 的.jpg") == "file:///tmp/%E6%88%91%20%E7%9A%84.jpg"
        )
        #expect(WebAddress.normalize("/tmp/my%20file.jpg") == "file:///tmp/my%20file.jpg")
        #expect(WebAddress.normalize("/tmp/100%.jpg") == "file:///tmp/100%25.jpg")

        #expect(WebAddress.normalize("/tmp/a@b.txt") == "file:///tmp/a@b.txt")

        let home = NSHomeDirectory()
        #expect(WebAddress.normalize("~/a.png") == "file://\(home)/a.png")
        #expect(WebAddress.normalize("~") == "file://\(home)")
        #expect(WebAddress.normalize("example.com/~a") == "https://example.com/~a")

        #expect(WebAddress.normalize("//example.com/x") == "https:////example.com/x")
    }

    @Test("补出来的那条地址，URL 认得出是文件")
    func theFileURLSurvivesURLParsing() {
        let url = URL(string: WebAddress.normalize("/tmp/我 的#1.jpg"))
        #expect(url?.isFileURL == true)
        #expect(url?.path == "/tmp/我 的#1.jpg")
        #expect(URL(string: WebAddress.normalize("/tmp/my%20file.jpg"))?.path == "/tmp/my file.jpg")
    }

    @Test("带行号的本机路径，行号活到拆行号那一步")
    func lineSuffixSurvivesURLParsing() throws {
        let colon = try #require(URL(string: WebAddress.normalize("/a/OverviewPage.vue:75")))
        #expect(Files.splitLocation(colon.path, fragment: colon.fragment)
            == FileLocation(path: "/a/OverviewPage.vue", line: 75))
        let hash = try #require(URL(string: WebAddress.normalize("/a/x.ts#L75")))
        #expect(Files.splitLocation(hash.path, fragment: hash.fragment)
            == FileLocation(path: "/a/x.ts", line: 75))
        let explicit = try #require(URL(string: "file:///a/x.ts#L9-L12"))
        #expect(Files.splitLocation(explicit.path, fragment: explicit.fragment)
            == FileLocation(path: "/a/x.ts", line: 9))
    }

    @Test("空的就是一个空白页，不是错误")
    func emptyIsABlankPage() {
        #expect(WebAddress.normalize("   ") == WebAddress.blank)
        #expect(WebAddress.normalize(WebAddress.blank) == WebAddress.blank)
    }

    @Test("地址栏里不显示 https:// 和那个孤零零的斜杠，但 http:// 要留着")
    func trimsOnlyTheNoiseFromTheDisplayedAddress() {
        #expect(WebAddress.forDisplay("https://ghostty.org/") == "ghostty.org")
        #expect(WebAddress.forDisplay("https://ghostty.org/docs") == "ghostty.org/docs")
        #expect(WebAddress.forDisplay("http://localhost:3000") == "http://localhost:3000")
        #expect(WebAddress.forDisplay(WebAddress.blank) == "")
    }

    @Test("地址里内嵌的账号密码被摘出来，不留在地址上")
    func splitsOutEmbeddedCredentials() {
        let split = WebAddress.split("https://admin:s3cret@example.com/panel")
        #expect(split.url == "https://example.com/panel")
        #expect(split.credential == WebCredential(user: "admin", password: "s3cret"))

        #expect(WebAddress.normalize("https://admin:s3cret@example.com") == "https://example.com")

        #expect(
            WebAddress.split("https://admin@example.com").credential
                == WebCredential(user: "admin", password: "")
        )

        #expect(WebAddress.split("https://example.com").credential == nil)
        #expect(WebAddress.split("https://@example.com").credential == nil)
        #expect(WebAddress.split("https://@example.com").url == "https://example.com")
    }

    @Test("认最后一个 @，路径和查询串里的 @ 不算")
    func picksTheRightAtSign() {
        let messy = WebAddress.split("https://user:a@b.com@example.com/x")
        #expect(messy.url == "https://example.com/x")
        #expect(messy.credential == WebCredential(user: "user", password: "a@b.com"))

        #expect(WebAddress.split("https://example.com/files/a@b.txt").credential == nil)
        #expect(WebAddress.split("https://example.com/?to=a@b.com").credential == nil)
    }

    @Test("补 scheme 时要跳过 userinfo 才看得见真正的主机名")
    func looksPastUserinfoWhenGuessingTheScheme() {
        let local = WebAddress.split("admin:pw@localhost:3000/x")
        #expect(local.url == "http://localhost:3000/x")
        #expect(local.credential == WebCredential(user: "admin", password: "pw"))
    }

    @Test("userinfo 是百分号编码的，解出来才是真密码")
    func decodesPercentEncoding() {
        let split = WebAddress.split("https://a%40b.com:p%40ss@example.com")
        #expect(split.credential == WebCredential(user: "a@b.com", password: "p@ss"))
    }
}
