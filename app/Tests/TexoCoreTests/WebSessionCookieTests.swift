import Foundation
import Testing

@testable import TexoCore

@Suite("会话 cookie 落盘")
struct WebSessionCookieTests {
    private func sessionTicket(_ extra: String = "HttpOnly; Secure") -> HTTPCookie {
        let header = ["Set-Cookie": "ticket=abc; Domain=.example.com; Path=/; \(extra)"]
        let url = URL(string: "https://example.com")!
        return HTTPCookie.cookies(withResponseHeaderFields: header, for: url)[0]
    }

    @Test("会话 cookie 改写之后真的持久了")
    func sessionCookiesBecomePersistent() {
        let before = sessionTicket()
        #expect(before.isSessionOnly)
        #expect(before.expiresDate == nil)

        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let after = WebSessionCookie.promoted(before, now: now)
        #expect(after != nil)
        #expect(after?.isSessionOnly == false)
        #expect(after?.expiresDate == now.addingTimeInterval(WebSessionCookie.lifetime))
    }

    @Test("改写只动过期时间，别的属性一个不丢")
    func promotionKeepsTheRestOfTheCookie() {
        let before = sessionTicket()
        let after = WebSessionCookie.promoted(before)
        #expect(after?.name == before.name)
        #expect(after?.value == before.value)
        #expect(after?.domain == before.domain)
        #expect(after?.path == before.path)
        #expect(after?.isSecure == before.isSecure)
        #expect(after?.isHTTPOnly == true)
        #expect(before.isHTTPOnly)
    }

    @Test("已经带过期时间的 cookie 一个字不动")
    func persistentCookiesAreLeftAlone() {
        let header = ["Set-Cookie": "keep=yes; Domain=.example.com; Path=/; Max-Age=86400"]
        let url = URL(string: "https://example.com")!
        let cookie = HTTPCookie.cookies(withResponseHeaderFields: header, for: url)[0]
        #expect(!cookie.isSessionOnly)
        #expect(WebSessionCookie.promoted(cookie) == nil)
    }

    @Test("过期时间是从改写那一刻起算的")
    func theWindowStartsAtPromotion() {
        let first = WebSessionCookie.promoted(sessionTicket(), now: Date(timeIntervalSince1970: 100))!
        let later = WebSessionCookie.promoted(sessionTicket(), now: Date(timeIntervalSince1970: 900))!
        #expect(later.expiresDate == first.expiresDate?.addingTimeInterval(800))
        #expect(WebSessionCookie.lifetime == 30 * 24 * 60 * 60)
    }
}
