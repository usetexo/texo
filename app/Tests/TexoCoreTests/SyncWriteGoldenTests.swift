import CryptoKit
import Foundation
import Testing

@testable import TexoCore

///
///
///
///
///
///
@Suite("同步写那半的跨语言契约")
struct SyncWriteGoldenTests {

    static let vaultKeyByte: UInt8 = 0x3C
    static let recoveryByte: UInt8 = 0xA7

    ///
    private func goldenURL() -> URL {
        TestSources.root
            .appendingPathComponent("test-fixtures/sync-write-golden.json")
    }

    @Test("规范串、条目 id、恢复卡、一份真容器")
    func matchesTheGoldenTheKotlinClientReads() throws {
        let vaultKey = Data(repeating: Self.vaultKeyByte, count: 32)
        let keys = DerivedKeys(master: SymmetricKey(data: vaultKey))

        let site = WebFormSite(profile: "", scheme: "HTTPS", host: "Example.COM", port: nil)
        let formKey = WebFormKey(site: site, user: "demo")
        var record = FormRecord(
            key: formKey,
            credential: WebCredential(user: "demo", password: "hunter2"),
            updatedAt: 1_786_000_000
        )
        record.previous = [
            VaultRecord.Superseded(user: "demo", password: "旧的", updatedAt: 1_785_000_000)
        ]
        let formID = keys.id(canonical: formKey.canonical)
        let plain = try JSONEncoder().encode(record)
        guard let box = keys.seal(plain, id: formID) else {
            Issue.record("封不上")
            return
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let container = try encoder.encode(
            ContainerShape(
                version: WebVault.version, cipher: "AES-256-GCM", kdf: "HKDF-SHA256",
                entries: [ContainerShape.Entry(id: formID, box: box.base64EncodedString())]
            )
        )

        let recovery = RecoveryKey(bytes: Data(repeating: Self.recoveryByte, count: 32))!
        let derivedRecovery = SyncAccount.derive(recovery: recovery)

        let golden: [String: Any] = [
            "vaultKey": vaultKey.base64EncodedString(),
            "canonical": [
                "form": formKey.canonical,
                "formOther": WebFormKey(
                    site: WebFormSite(
                        profile: "8b4f2a1c-0000-0000-0000-000000000000",
                        scheme: "HTTP", host: "Intranet.Example", port: 8080
                    ),
                    user: "Admin"
                ).canonical,
                "formHttpDefault": WebFormKey(
                    site: WebFormSite(profile: "", scheme: "http", host: "a.example", port: nil),
                    user: "u"
                ).canonical,
                "remote": RemoteRecord.canonical(name: "Core"),
                "profile": ProfileRecord.canonical(id: "8B4F2A1C-0000-0000-0000-000000000000"),
            ],
            "entryIDs": [
                "form": formID,
                "remote": keys.id(canonical: RemoteRecord.canonical(name: "Core")),
            ],
            "recovery": [
                "bytes": recovery.bytes.base64EncodedString(),
                "formatted": recovery.formatted,
                "authHash": derivedRecovery.authHash.base64EncodedString(),
                "kek": derivedRecovery.kek.withUnsafeBytes { Data($0) }.base64EncodedString(),
            ],
            "container": String(data: container, encoding: .utf8)!,
            "form": [
                "profile": record.profile, "scheme": record.scheme, "host": record.host,
                "port": record.port, "user": record.user, "password": record.password,
                "updatedAt": record.updatedAt!,
                "previousPassword": record.previous![0].password,
            ],
        ]
        let text = String(
            data: try JSONSerialization.data(
                withJSONObject: golden, options: [.prettyPrinted, .sortedKeys]
            ),
            encoding: .utf8
        )! + "\n"

        let url = goldenURL()
        if ProcessInfo.processInfo.environment["TEXO_UPDATE_GOLDEN"] != nil {
            try text.write(to: url, atomically: true, encoding: .utf8)
            return
        }
        let have = try String(contentsOf: url, encoding: .utf8)
        let mine = try JSONSerialization.jsonObject(with: Data(text.utf8)) as! [String: Any]
        let theirs = try JSONSerialization.jsonObject(with: Data(have.utf8)) as! [String: Any]
        for key in ["canonical", "entryIDs", "recovery", "form", "vaultKey"] {
            #expect(
                NSDictionary(dictionary: mine[key] as? [String: Any] ?? [:])
                    == NSDictionary(dictionary: theirs[key] as? [String: Any] ?? [:]),
                "\(key) 变了。确认这是有意的，然后 TEXO_UPDATE_GOLDEN=1 重新生成，并且把 Kotlin 那边一起改掉。"
            )
        }
        #expect(mine["vaultKey"] as? String == theirs["vaultKey"] as? String)
    }

    private struct ContainerShape: Codable {
        var version: Int
        var cipher: String
        var kdf: String
        var entries: [Entry]
        struct Entry: Codable {
            var id: String
            var box: String
        }
    }
}
