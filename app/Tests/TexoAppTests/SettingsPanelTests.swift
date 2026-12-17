import AppKit
import Foundation
import Testing
@testable import TexoApp
@testable import TexoCore

@MainActor
@Suite(.serialized, AppKitTestScope())
struct SettingsPanelTests {
    private static func repoRoot() -> URL {
        if let path = ProcessInfo.processInfo.environment["TEXO_TEST_SOURCE_ROOT"], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    @Test func sidebarPagesMatchDS28OrderAndHostRouting() {
        let expected: [SettingsPage] = [.general, .sessions, .texoAgent, .web, .sync, .archive, .about]
        #expect(SettingsPage.sidebarPages(for: .internal) == expected)
        #expect(SettingsPage.sidebarPages(for: .external) == [.general, .sessions, .texoAgent, .web, .archive, .about])
        for page in [SettingsPage.sync, .remotes] {
            #expect(page.host(for: .external) == .general)
            #expect(page.host(for: .internal) == .sync)
        }

        for page in SettingsPage.allCases {
            #expect(SettingsPage.sidebarPages.contains(page.host))
            #expect(NSImage(systemSymbolName: page.symbolName, accessibilityDescription: nil) != nil,
                    "Missing SF Symbol \(page.symbolName) for \(page.rawValue)")
        }
        #expect(SettingsPage.profiles.host == .web)
        #expect(SettingsPage.passwords.host == .web)
    }

    @Test func lastViewedDefaultsToGeneralWhenUnset() {
        let key = "settingsLastPage"
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: key)
        defer {
            if let previous {
                defaults.set(previous, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }
        defaults.removeObject(forKey: key)
        #expect(SettingsPage.lastViewed == .general)
    }

    @Test func sidebarTitlesFitWithoutTruncationInEnglishAndChinese() throws {
        let stringsURL = Self.repoRoot()
            .appendingPathComponent("app/Resources/Localization/zh-Hans.lproj/Localizable.strings")
        let table = try #require(NSDictionary(contentsOf: stringsURL) as? [String: String])
        let font = NSFont.systemFont(ofSize: MacType.list)

        for page in SettingsPage.sidebarPages(for: .internal) {
            let container = NSView(frame: NSRect(x: 0, y: 0, width: SettingsKit.Metrics.sidebarInnerWidth - 16, height: 30))
            let item = SettingsRootView.SidebarItem(page: page, onTap: {})
            container.addSubview(item)
            NSLayoutConstraint.activate([
                item.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                item.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                item.topAnchor.constraint(equalTo: container.topAnchor),
            ])
            container.layoutSubtreeIfNeeded()

            let titleField = try #require(item.descendants(NSTextField.self).first)
            let availableWidth = titleField.bounds.width
            #expect(availableWidth > 0, "Sidebar title field has zero width for \(page.rawValue)")

            let englishProbe = NSTextField(labelWithString: page.title)
            englishProbe.font = font
            let englishWidth = ceil(englishProbe.fittingSize.width)
            #expect(englishWidth <= availableWidth, "English title '\(page.title)' width \(englishWidth) > \(availableWidth)")

            let chinese = table[page.title] ?? page.title
            let chineseProbe = NSTextField(labelWithString: chinese)
            chineseProbe.font = font
            let chineseWidth = ceil(chineseProbe.fittingSize.width)
            #expect(chineseWidth <= availableWidth, "Chinese title '\(chinese)' width \(chineseWidth) > \(availableWidth)")
        }
    }

    @Test func everyPageBuildsCardedPartsAndUnloadsOnWindowClose() throws {
        let tempRoot = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("texo-settings-panel-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        let previousHome = getenv("TEXO_HOME").map { String(cString: $0) }
        setenv("TEXO_HOME", tempRoot.path, 1)
        defer {
            _ = WorkspacePersistence.waitForPendingIO(timeout: 10)
            if let previousHome {
                setenv("TEXO_HOME", previousHome, 1)
            } else {
                unsetenv("TEXO_HOME")
            }
            try? FileManager.default.removeItem(at: tempRoot)
        }

        let model = WorkspaceModel()
        defer { model.stop() }

        for page in SettingsPage.sidebarPages(for: .internal) {
            let parts = SettingsPages.parts(for: page, model: model, expandSync: false)
            #expect(!parts.isEmpty, "Page \(page.rawValue) has no parts")
            for part in parts {
                let cards = part.view.descendants(NativeSurfaceView.self).filter { $0.cornerRadius == 8 }
                #expect(!cards.isEmpty, "Page \(page.rawValue) has a part without a rounded-8 card")
            }
        }

        let window = NSWindow(
            contentRect: NSRect(
                x: -20_000,
                y: -20_000,
                width: SettingsKit.Metrics.windowDefaultSize.width,
                height: SettingsKit.Metrics.windowDefaultSize.height
            ),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let rootView = SettingsRootView(model: model, page: .general)
        window.contentView = rootView
        rootView.layoutSubtreeIfNeeded()
        #expect(rootView.displayedHeaderTitle == L10n.tr("General"))
        #expect(rootView.visibleSidebarPages == SettingsPage.sidebarPages)

        if BuildEdition.current == .external {
            for query in ["同步", "sync", "machines"] {
                rootView.applySearch(query)
                #expect(rootView.visibleSidebarPages.isEmpty)
            }
            rootView.applySearch("")
            rootView.show(.archive)
            rootView.show(.remotes)
            #expect(rootView.page == .general)
            #expect(SettingsRootView(model: model, page: .sync).page == .general)
        }

        rootView.show(.web)
        #expect(rootView.displayedHeaderTitle == L10n.tr("Web"))

        rootView.applySearch("archive")
        #expect(rootView.visibleSidebarPages == [.archive])
        #expect(rootView.page == .archive)
        #expect(rootView.displayedHeaderTitle == L10n.tr("Archive"))

        rootView.applySearch("")
        #expect(rootView.visibleSidebarPages == SettingsPage.sidebarPages)

        rootView.show(.general)
        let openParts = rootView.partCount
        #expect(rootView.visible)
        #expect(openParts > 0)

        window.close()
        #expect(!rootView.visible)
        #expect(rootView.partCount == 0)

        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        #expect(rootView.visible)
        #expect(rootView.partCount == openParts)
    }

    @Test func enumDisplayLabelsAvoidWireTokensAndRawCJK() {
        for mode in [ClaudeAuthMode.oauth, .apiKey, .bedrock, .vertex, .foundry, .unknown] {
            #expect(!mode.shortLabel.contains("_"))
            #expect(!mode.shortLabel.isEmpty)
        }
        let hasCJK: (String) -> Bool = { text in
            text.unicodeScalars.contains { (0x4E00 ... 0x9FFF).contains($0.value) }
        }
        for appearance in AppAppearance.allCases {
            #expect(!hasCJK(appearance.label))
        }
        for mode in IsolationMode.allCases {
            #expect(!hasCJK(mode.label))
            #expect(!hasCJK(mode.toggleLabel))
        }
    }
}
