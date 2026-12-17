import XCTest
@testable import TexoCore

final class L10nTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "L10nTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        super.tearDown()
    }

    func testSystemPreferenceFollowsChineseLocalization() {
        XCTAssertEqual(
            L10n.effectiveLanguage(preference: .system, preferredLocalizations: ["zh-Hans", "en"]),
            .simplifiedChinese)
        XCTAssertEqual(
            L10n.effectiveLanguage(preference: .system, preferredLocalizations: ["zh-Hant"]),
            .simplifiedChinese)
    }

    func testSystemPreferenceFallsBackToEnglish() {
        XCTAssertEqual(
            L10n.effectiveLanguage(preference: .system, preferredLocalizations: ["en"]),
            .english)
        XCTAssertEqual(
            L10n.effectiveLanguage(preference: .system, preferredLocalizations: ["fr-FR"]),
            .english)
        XCTAssertEqual(
            L10n.effectiveLanguage(preference: .system, preferredLocalizations: []),
            .english)
    }

    func testExplicitPreferenceWinsOverSystem() {
        XCTAssertEqual(
            L10n.effectiveLanguage(preference: .english, preferredLocalizations: ["zh-Hans"]),
            .english)
        XCTAssertEqual(
            L10n.effectiveLanguage(preference: .simplifiedChinese, preferredLocalizations: ["en"]),
            .simplifiedChinese)
    }

    func testPreferenceIsUnsetByDefault() {
        XCTAssertEqual(L10n.currentLanguage(defaults: defaults), .system)
    }

    func testApplyStoresPreferenceAndAppleLanguages() {
        XCTAssertTrue(L10n.apply(.english, defaults: defaults))
        XCTAssertEqual(L10n.currentLanguage(defaults: defaults), .english)
        XCTAssertEqual(defaults.stringArray(forKey: UILanguage.appleLanguagesKey), ["en"])
        XCTAssertFalse(L10n.apply(.english, defaults: defaults))
    }

    func testApplySystemClearsLanguageOverride() {
        L10n.apply(.simplifiedChinese, defaults: defaults)
        XCTAssertTrue(L10n.apply(.system, defaults: defaults))
        XCTAssertEqual(L10n.currentLanguage(defaults: defaults), .system)
        let persisted = defaults.persistentDomain(forName: suiteName)
        XCTAssertNil(persisted?[UILanguage.appleLanguagesKey])
    }

    func testEnglishReturnsSourceText() {
        XCTAssertEqual(L10n.translated("Archive", language: .english, bundle: .main), "Archive")
        XCTAssertEqual(L10n.tr(""), "")
    }

    func testStatusDisplayPreservesWireReasonsAndCustomText() {
        XCTAssertEqual(SessionState.reviewPendingReason, "查看结果")
        XCTAssertEqual(SessionState.displayReason(SessionState.reviewPendingReason), L10n.tr("Review result"))
        XCTAssertEqual(SessionState.displayReason("确认发布 v2"), "确认发布 v2")
    }

    func testMissingChineseTranslationFallsBackToEnglishSource() {
        XCTAssertEqual(L10n.translated("No such key", language: .simplifiedChinese, bundle: .main),
                       "No such key")
    }

    func testChineseTableLoadsThroughCFBundle() throws {
        let resources = TestSources.root
            .appendingPathComponent("app/Resources/Localization/zh-Hans.lproj")
        let source = resources.appendingPathComponent("Localizable.strings")
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path),
                      "缺少中文文案表：\(source.path)")

        let bundleURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("L10n-\(UUID().uuidString).bundle")
        let contents = bundleURL.appendingPathComponent("Contents")
        let destination = contents.appendingPathComponent("Resources/zh-Hans.lproj")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: bundleURL) }
        try FileManager.default.copyItem(at: source, to: destination.appendingPathComponent("Localizable.strings"))
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
          <key>CFBundleIdentifier</key><string>com.usetexo.tests.l10n</string>
          <key>CFBundlePackageType</key><string>BNDL</string>
          <key>CFBundleDevelopmentRegion</key><string>zh-Hans</string>
          <key>CFBundleLocalizations</key><array><string>zh-Hans</string><string>en</string></array>
        </dict></plist>
        """
        try plist.write(to: contents.appendingPathComponent("Info.plist"), atomically: true, encoding: .utf8)

        let bundle = try XCTUnwrap(Bundle(url: bundleURL))
        XCTAssertEqual(bundle.localizedString(forKey: "Archive", value: "Archive", table: nil), "归档")
        XCTAssertEqual(bundle.localizedString(forKey: "New", value: "New", table: nil), "新建")
        XCTAssertEqual(
            bundle.localizedString(forKey: "Restart Texo to apply. Current: %@.",
                                  value: "Restart Texo to apply. Current: %@.", table: nil),
            "重启 Texo 后生效。当前：%@。")
        let format = "Waiting for you: %@"
        let customReason = "核对 PR #17"
        XCTAssertEqual(String(format: L10n.translated(format, language: .english, bundle: bundle), customReason),
                       "Waiting for you: 核对 PR #17")
        XCTAssertEqual(String(format: L10n.translated(format, language: .simplifiedChinese, bundle: bundle), customReason),
                       "在等你：核对 PR #17")
        XCTAssertEqual(String(format: L10n.translated("Changes %lld", language: .simplifiedChinese, bundle: bundle), 7),
                       "改动 7")
        XCTAssertEqual(bundle.localizedString(forKey: "No such key", value: "No such key", table: nil),
                       "No such key")
    }
}
