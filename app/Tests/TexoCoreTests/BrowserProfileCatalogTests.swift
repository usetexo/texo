import Foundation
import Testing
@testable import TexoCore

@Suite("Formal browser identity catalog")
struct BrowserProfileCatalogTests {
    let a = WebProfile(id: UUID(uuidString: "111111AB-1111-1111-1111-111111111111")!, name: "demo")
    let b = WebProfile(id: UUID(uuidString: "22222222-2222-2222-2222-222222222222")!, name: "other")
    @Test func defaultAndExactSelectors() throws {
        let catalog = BrowserProfileCatalog(profiles: [b, a])
        #expect(try catalog.resolve(["id": "default"]) == nil)
        #expect(try catalog.resolve(["name": "默认"]) == nil)
        #expect(try catalog.resolve(["name": "Default"]) == nil)
        #expect(try catalog.resolve(["id": a.token.lowercased()]) == a.token)
        #expect(try catalog.resolve(["name": "demo"]) == a.token)
        let page = catalog.page(offset: 0, limit: 2)
        let rows = try #require(page["profiles"] as? [[String: Any]])
        #expect(rows.count == 2)
        #expect(rows[0]["id"] as? String == "default")
        #expect(rows[0]["is_default"] as? Bool == true)
        #expect(rows[1]["id"] as? String == a.token)
        #expect(page["has_more"] as? Bool == true)
        #expect(catalog.page(offset: 2, limit: 2)["has_more"] as? Bool == false)
        #expect(catalog.identity(token: "missing")["exists"] as? Bool == false)
        #expect(catalog.identity(token: "missing")["is_default"] as? Bool == false)
    }
    @Test func rejectsUnknownAmbiguousAndMalformed() throws {
        let catalog = BrowserProfileCatalog(profiles: [a, WebProfile(id: b.id, name: "demo")])
        for selector in [["id": "demo"], ["name": "DEMO"], ["name": "missing"], [:],
                         ["id": "default", "name": "demo"], ["name": String(repeating: "x", count: 1025)]] {
            #expect(throws: BrowserProfileCatalog.Failure.self) { try catalog.resolve(selector) }
        }
        do { _ = try catalog.resolve(["name": "demo"]); Issue.record("ambiguous name accepted") }
        catch let error as BrowserProfileCatalog.Failure { #expect(error.code == "ambiguous_profile") }
        #expect(try catalog.resolve(["id": a.token]) == a.token)
        let collision = BrowserProfileCatalog(profiles: [WebProfile(name: "默认")])
        #expect(throws: BrowserProfileCatalog.Failure.self) { try collision.resolve(["name": "默认"]) }
        #expect(try collision.resolve(["id": "default"]) == nil)
    }
    @Test func boundedProjectionAndEmptyVault() throws {
        let empty = BrowserProfileCatalog(profiles: []).page(offset: 0, limit: 40)
        #expect((empty["profiles"] as? [[String: Any]])?.count == 1)
        let catalog = BrowserProfileCatalog(profiles: [WebProfile(id: a.id, name: String(repeating: "x", count: 2000))])
        let row = catalog.identity(token: a.token)
        #expect((row["name"] as? String)?.count == 256)
        #expect(row["name_truncated"] as? Bool == true)
        #expect(Set(row.keys) == ["id", "name", "name_truncated", "is_default", "exists"])
        #expect(try JSONSerialization.data(withJSONObject: catalog.page(offset: 0, limit: 40)).count < 2048)
    }
}
