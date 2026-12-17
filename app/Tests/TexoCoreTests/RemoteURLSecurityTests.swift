import Foundation
import Testing
@testable import TexoCore

@Suite("远程 URL 安全校验与隔离会话")
struct RemoteURLSecurityTests {
    @Test("仅允许 http/https，拒绝 file/ftp/data/javascript 等其他协议")
    func enforcesHTTPAndHTTPSSchemes() throws {
        let publicResolver: RemoteURLSecurity.HostResolver = { _ in ["93.184.216.34"] }
        try RemoteURLSecurity.validateRemoteHTTPURL(
            try #require(URL(string: "https://example.com/a.png")),
            resolver: publicResolver
        )
        try RemoteURLSecurity.validateRemoteHTTPURL(
            try #require(URL(string: "http://example.com/a.png")),
            resolver: publicResolver
        )

        for raw in [
            "file:///etc/passwd",
            "ftp://example.com/a.png",
            "data:image/png;base64,AAAA",
            "javascript:alert(1)",
            "gopher://example.com/1",
        ] {
            let url = try #require(URL(string: raw))
            #expect(throws: RemoteURLSecurity.ValidationError.unsupportedScheme) {
                try RemoteURLSecurity.validateRemoteHTTPURLSyntactically(url)
            }
        }
    }

    @Test("拒绝环回、私网、链路本地、ULA、IPv4-mapped IPv6 与非规范 IP 字面量")
    func blocksLoopbackPrivateAndLinkLocalTargets() throws {
        let blockedURLs = [
            "http://localhost/a.png",
            "https://LOCALHOST./a.png",
            "http://api.localhost/a.png",
            "http://printer.local/a.png",
            "http://host.localdomain/a.png",
            "http://metadata.google.internal/computeMetadata/v1/",
            "http://127.0.0.1/a.png",
            "http://127.255.255.254/a.png",
            "http://127.1/a.png",
            "http://0x7f000001/a.png",
            "http://2130706433/a.png",
            "http://0177.0.0.1/a.png",
            "http://012.0.0.1/a.png",
            "http://010.0.0.1/a.png",
            "http://0.0.0.0/a.png",
            "http://0/a.png",
            "http://10.0.0.1/a.png",
            "http://172.16.0.1/a.png",
            "http://172.31.255.254/a.png",
            "http://192.168.1.1/a.png",
            "http://169.254.169.254/latest/meta-data/",
            "http://100.64.0.1/a.png",
            "http://224.0.0.1/a.png",
            "http://255.255.255.255/a.png",
            "http://[::1]/a.png",
            "http://[::]/a.png",
            "http://[fc00::1]/a.png",
            "http://[fd12:3456::1]/a.png",
            "http://[fe80::1]/a.png",
            "http://[fe80::1%25en0]/a.png",
            "http://[ff02::1]/a.png",
            "http://[::ffff:127.0.0.1]/a.png",
            "http://[::ffff:10.0.0.1]/a.png",
            "http://[::ffff:169.254.169.254]/a.png",
            "http://[::ffff:192.168.1.1]/a.png",
            "http://[64:ff9b::127.0.0.1]/a.png",
        ]
        for raw in blockedURLs {
            let url = try #require(URL(string: raw), "invalid test URL: \(raw)")
            #expect(throws: RemoteURLSecurity.ValidationError.blockedHost, "expected blockedHost for \(raw)") {
                try RemoteURLSecurity.validateRemoteHTTPURLSyntactically(url)
            }
        }
    }

    @Test("允许公网 IP 字面量，拒绝 DNS 解析到私网或环回地址以及无法解析的域名")
    func validatesPublicIPsAndDNSResolution() throws {
        try RemoteURLSecurity.validateRemoteHTTPURL(
            try #require(URL(string: "https://93.184.216.34/a.png")),
            resolver: { _ in Issue.record("IP literal should not trigger DNS"); return [] }
        )
        try RemoteURLSecurity.validateRemoteHTTPURL(
            try #require(URL(string: "https://[2606:2800:220:1:248:1893:25c8:1946]/a.png")),
            resolver: { _ in Issue.record("IPv6 literal should not trigger DNS"); return [] }
        )

        let domain = try #require(URL(string: "https://rebind.example/a.png"))
        #expect(throws: RemoteURLSecurity.ValidationError.blockedHost) {
            try RemoteURLSecurity.validateRemoteHTTPURL(domain, resolver: { _ in ["127.0.0.1"] })
        }
        #expect(throws: RemoteURLSecurity.ValidationError.blockedHost) {
            try RemoteURLSecurity.validateRemoteHTTPURL(domain, resolver: { _ in ["93.184.216.34", "10.0.0.5"] })
        }
        #expect(throws: RemoteURLSecurity.ValidationError.blockedHost) {
            try RemoteURLSecurity.validateRemoteHTTPURL(domain, resolver: { _ in ["fe80::1"] })
        }
        #expect(throws: RemoteURLSecurity.ValidationError.unresolvableHost) {
            try RemoteURLSecurity.validateRemoteHTTPURL(domain, resolver: { _ in [] })
        }
    }

    @Test("隔离会话配置为 ephemeral 且不共享 Cookie、凭据与缓存")
    func ephemeralConfigurationIsolatesState() {
        let config = RemoteURLSecurity.makeEphemeralConfiguration()
        #expect(!config.httpShouldSetCookies)
        #expect(config.httpCookieAcceptPolicy == .never)
        #expect(config.httpCookieStorage == nil)
        #expect(config.urlCredentialStorage == nil)
        #expect(config.urlCache == nil)
        #expect(config.requestCachePolicy == .reloadIgnoringLocalCacheData)
    }

    @Test("AgentMarkdownImage 区分远程 HTTP(S) 图片与本地图片")
    func distinguishesRemoteHTTPImages() throws {
        let https = try #require(AgentMarkdownImage.parse("![Logo](https://cdn.example.com/logo.png)"))
        #expect(https.isRemoteHTTP)
        #expect(https.remoteHostDisplay == "cdn.example.com")

        let http = try #require(AgentMarkdownImage.parse("![Pic](http://img.example.org/a.png)"))
        #expect(http.isRemoteHTTP)
        #expect(http.remoteHostDisplay == "img.example.org")

        let local = try #require(AgentMarkdownImage.parse("![Local](/tmp/qr.png)"))
        #expect(!local.isRemoteHTTP)

        let file = try #require(AgentMarkdownImage.parse("![File](file:///tmp/qr.png)"))
        #expect(!file.isRemoteHTTP)
    }
}
