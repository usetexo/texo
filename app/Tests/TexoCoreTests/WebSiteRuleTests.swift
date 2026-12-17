import Foundation
import Testing

@testable import TexoCore

@Suite("站点名单")
struct WebSiteRuleTests {
    @Test("按域名后缀匹配：子域算，别的域不算")
    func suffix() {
        let sites = ["bilibili.com", "b23.tv"]
        #expect(WebSiteRule.matches(url: "https://www.bilibili.com/video/BV1/", sites: sites))
        #expect(WebSiteRule.matches(url: "https://passport.bilibili.com/login", sites: sites))
        #expect(WebSiteRule.matches(url: "https://bilibili.com/", sites: sites))
        #expect(WebSiteRule.matches(url: "https://b23.tv/abc", sites: sites))
        #expect(!WebSiteRule.matches(url: "https://notbilibili.com/", sites: sites))
        #expect(!WebSiteRule.matches(url: "https://bilibili.com.evil.io/", sites: sites))
        #expect(!WebSiteRule.matches(url: "https://github.com/", sites: sites))
    }

    @Test("名单项是人敲的：带 scheme、路径、空白、大小写都认")
    func sloppyEntries() {
        let sites = [" https://www.Bilibili.com/some/path ", "", "  "]
        #expect(WebSiteRule.matches(url: "https://www.bilibili.com/", sites: sites))
        #expect(WebSiteRule.matches(url: "https://cdn.www.bilibili.com/", sites: sites))
        #expect(!WebSiteRule.matches(url: "https://bilibili.com/", sites: sites), "写的是 www，裸域不算它的子域")
    }

    @Test("没有主机的地址不匹配任何名单")
    func noHost() {
        #expect(WebSiteRule.host(of: "about:blank") == nil)
        #expect(!WebSiteRule.matches(url: "about:blank", sites: ["bilibili.com"]))
        #expect(!WebSiteRule.matches(url: "", sites: ["bilibili.com"]))
        #expect(!WebSiteRule.matches(url: "https://x.com/", sites: []))
    }

    @Test("本机地址带端口也认")
    func localhost() {
        #expect(WebSiteRule.matches(url: "http://127.0.0.1:8080/x", sites: ["127.0.0.1"]))
        #expect(WebSiteRule.host(of: "localhost:3000") == "localhost")
    }
}
