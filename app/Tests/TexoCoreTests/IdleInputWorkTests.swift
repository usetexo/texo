import Combine
import Foundation
import Testing
@testable import TexoCore

@MainActor
struct IdleInputWorkTests {
    private func wait(_ predicate: () -> Bool) async -> Bool {
        for _ in 0..<250 {
            if predicate() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    @Test func visibleDirectoryAndPreviewFollowEventsWithoutPeriodicReads() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("idle-files-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let note = root.appendingPathComponent("note.md")
        try Data("# initial".utf8).write(to: note)
        let activity = FileActivity(fallbackInterval: 60, latency: 0.02)
        let browser = FileBrowser(path: root.path)
        let list = Task { await browser.observe(activity: activity) }
        defer { list.cancel() }
        #expect(await wait { activity.isSettled && browser.listingReadCount >= 1 && browser.entries.count == 1 })
        try await Task.sleep(for: .milliseconds(700))
        let quiet = browser.listingReadCount
        try await Task.sleep(for: .milliseconds(2200))
        #expect(browser.listingReadCount == quiet)
        browser.showsHidden.toggle()
        #expect(browser.listingReadCount == quiet)
        let added = root.appendingPathComponent("added.txt")
        try Data("new".utf8).write(to: added, options: .atomic)
        #expect(await wait { browser.entries.contains { $0.path == added.path } })
        await browser.open(try #require(browser.entries.first { $0.path == note.path }))
        list.cancel(); await list.value
        let preview = Task { await browser.observe(activity: activity) }
        defer { preview.cancel() }
        try await Task.sleep(for: .milliseconds(800))
        let listings = browser.listingReadCount
        try Data("# replacement".utf8).write(to: note, options: .atomic)
        #expect(await wait { browser.preview == .text("# replacement") })
        #expect(browser.listingReadCount == listings)
        try FileManager.default.removeItem(at: note)
        #expect(await wait { browser.viewing == nil && browser.preview == nil })
        preview.cancel(); await preview.value
        #expect(await wait { activity.subscriptionCount == 0 })
    }

    @Test func directorySubscriptionIgnoresUnrelatedDescendantWritesAndRecoversReplacement() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("shallow-files-\(UUID())")
        let nested = root.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let file = nested.appendingPathComponent("deep.txt")
        try Data("before".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: root) }
        let activity = FileActivity(fallbackInterval: 60, latency: 0.02)
        let browser = FileBrowser(path: root.path)
        let task = Task { await browser.observe(activity: activity) }
        defer { task.cancel() }
        #expect(await wait { activity.isSettled && browser.listingReadCount >= 1 && browser.entries.count == 1 })
        try await Task.sleep(for: .milliseconds(700))
        let before = browser.listingReadCount
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: Data("after!".utf8)); try handle.close()
        try await Task.sleep(for: .milliseconds(900))
        #expect(browser.listingReadCount == before)
        try FileManager.default.removeItem(at: root)
        #expect(await wait { browser.failure != nil })
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data().write(to: root.appendingPathComponent("restored.txt"))
        #expect(await wait { browser.failure == nil && browser.entries.first?.name == "restored.txt" })
        task.cancel(); await task.value
    }
}
