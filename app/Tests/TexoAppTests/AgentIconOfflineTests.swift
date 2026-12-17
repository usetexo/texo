import AppKit
import Foundation
import Testing
@testable import TexoApp

@MainActor
@Suite(.serialized, AppKitTestScope())
struct AgentIconOfflineTests {
    private static func hasVisibleInk(_ image: NSImage) -> Bool {
        let side = 32
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { return false }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        NSGraphicsContext.restoreGraphicsState()
        for x in 0..<side {
            for y in 0..<side where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.05 {
                return true
            }
        }
        return false
    }

    @Test("图标加载完全离线：空本地缓存不触发网络下载，忽略旧网络环境变量")
    func iconStoreNeverFetchesOverNetwork() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("texo-agent-icon-offline-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = AgentIconStore()
        store.start(environment: [
            "TEXO_PROBE": "1",
            "TEXO_PROBE_ICON_CACHE": root.path,
            "TEXO_PROBE_ICON_NETWORK": "1",
        ])
        for _ in 0..<100 where !store.finished {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(store.finished)
        #expect(store.images.isEmpty)
        let contents = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(contents.isEmpty, "离线加载不会向本地缓存写入任何网络下载文件")

        let missing = root.appendingPathComponent("does-not-exist", isDirectory: true)
        let missingStore = AgentIconStore()
        missingStore.start(environment: [
            "TEXO_PROBE": "1",
            "TEXO_PROBE_ICON_CACHE": missing.path,
            "TEXO_PROBE_ICON_NETWORK": "1",
        ])
        #expect(missingStore.finished)
        #expect(missingStore.images.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: missing.path))
    }

    @Test("缺失或损坏的本地图标安全返回 nil 且不触发外部请求")
    func missingOrCorruptedLocalAssetsReturnNil() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("texo-agent-icon-corrupt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        for agent in MenuIcon.Agent.allCases where agent != .ctxAgent {
            let glyph = try #require(AgentGlyph.glyph(for: agent))
            #expect(glyph.load(from: root) == nil)
            let target = root.appendingPathComponent(glyph.light.digest)
            try Data("not-a-valid-png".utf8).write(to: target)
            #expect(glyph.light.load(from: root) == nil)
            #expect(glyph.load(from: root) == nil)
        }
    }

    @Test("缺图标时 MenuIcon 始终本地回退到内置图标、缩写或系统 SF Symbol")
    func menuIconsFallbackLocallyWithoutNetwork() throws {
        for agent in MenuIcon.Agent.allCases {
            let panel = try #require(MenuIcon.agent(agent, inApp: true).image)
            let tui = try #require(MenuIcon.agent(agent, inApp: false).image)
            #expect(Self.hasVisibleInk(panel), "\(agent.rawValue) 界面版图标应本地可见")
            #expect(Self.hasVisibleInk(tui), "\(agent.rawValue) TUI 图标应本地可见")
            #expect(panel.tiffRepresentation != tui.tiffRepresentation,
                    "\(agent.rawValue) 界面版与 TUI 图标应可区分")
        }
    }
}
