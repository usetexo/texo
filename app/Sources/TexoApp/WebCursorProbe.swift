import AppKit
import TexoCore
import Foundation
import CEFBridge
import SwiftUI

///
/// ```sh
/// TEXO_PROBE=webcursor app/.build/debug/Context
/// ```
///
///
///
///
enum WebCursorProbe {
    private static let windowSize = NSSize(width: 900, height: 600)

    private static var onScreen: Bool {
        ProcessInfo.processInfo.environment["TEXO_ONSCREEN"] == "1"
    }

    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }

        guard let page = writeProbePage() else {
            print("✗ 写不出探针页面")
            return false
        }
        defer { try? FileManager.default.removeItem(at: page.deletingLastPathComponent()) }

        if !onScreen {
            print("  ! 没开 TEXO_ONSCREEN=1：只判「藏没藏起来」和「有没有离开窗口」，"
                + "不往页面上真送鼠标（离屏窗口收不到）")
        }

        let entries = ["cursorA", "cursorB", "cursorC"].map {
            DeckEntry(id: $0, pane: WebPane(sessionID: $0, url: page.absoluteString))
        }
        let selection = DeckSelection(entries[0].id)

        let origin = onScreen
            ? CGPoint(x: 120, y: 120)
            : CGPoint(x: -10000, y: -10000)
        let window = NSWindow(
            contentRect: NSRect(origin: origin, size: windowSize),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = NSHostingView(
            rootView: DeckHarness(selection: selection, entries: entries)
        )
        window.acceptsMouseMovedEvents = true
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }

        for entry in entries { entry.pane.start() }
        for entry in entries {
            check(waitForLoad(entry.pane), "\(entry.id) 那一页加载完了", entry.pane.currentURL)
        }
        ProbeSupport.settle(0.5)

        for entry in entries {
            let active = entry.id == selection.current
            guard let webView = entry.pane.chromiumView else {
                check(false, "\(entry.id)：view 还在", "webView 是 nil")
                continue
            }
            check(webView.window === window, "\(entry.id) 还在窗口里",
                  "window = \(webView.window.map { "\($0)" } ?? "nil")")
            if active {
                check(!webView.isHiddenOrHasHiddenAncestor,
                      "当前这一只没被藏起来", "自己把自己藏了")
            } else {
                check(webView.isHiddenOrHasHiddenAncestor,
                      "藏着的 \(entry.id) 在 AppKit 那边真的藏起来了",
                      "只是透明 —— 它的 tracking area 还在跟着抢光标")
            }
        }

        selection.current = entries[1].id
        ProbeSupport.settle(0.6)
        for entry in entries {
            guard let webView = entry.pane.chromiumView else { continue }
            let shouldShow = entry.id == selection.current
            check(webView.isHiddenOrHasHiddenAncestor == !shouldShow,
                  "切到 \(selection.current) 之后，\(entry.id) 的藏露跟着换了",
                  "isHidden=\(webView.isHiddenOrHasHiddenAncestor)，该是 \(!shouldShow)")
        }

        //
        window.setContentSize(NSSize(width: windowSize.width * 0.6, height: windowSize.height))
        ProbeSupport.settle(0.8)
        let narrowed = pageWidth(entries[1].pane)
        check(narrowed.map { $0 > 0 } ?? false, "窗口拉窄之后，当前这一页读得出宽度",
              "\(narrowed.map(String.init) ?? "读不到")")
        selection.current = entries[2].id
        ProbeSupport.settle(0.8)
        check(pageWidth(entries[2].pane) == narrowed,
              "藏着的时候窗口拉窄了，切过去那一页也是新宽度",
              "当前 \(narrowed.map(String.init) ?? "?")，"
                  + "藏着的 \(pageWidth(entries[2].pane).map(String.init) ?? "?")")
        window.setContentSize(windowSize)
        selection.current = entries[0].id
        ProbeSupport.settle(0.6)

        guard onScreen else { return ok }

        let point = CGPoint(x: windowSize.width / 2, y: windowSize.height / 2 - 40)
        for entry in entries { _ = evaluate(entry.pane, "window.__moves = 0") }
        var active = false
        for _ in 0 ..< 3 where !active {
            NSApp.activate(ignoringOtherApps: true)
            active = pumpUntil(1.5) { NSApp.isActive }
        }
        if !active { print("  ! 没抢到前台（NSApp.isActive=false）") }
        moveMouse(in: window, around: point)

        let front = entries.first { $0.id == selection.current }
        let activeMoves = front.flatMap { mouseMoves($0.pane) } ?? -1
        guard activeMoves > 0 else {
            print("  ! 鼠标事件没送进去（当前这一页也是 \(activeMoves) 次，"
                + "NSApp.isActive=\(NSApp.isActive)），"
                + "这一段不算数 —— 上面那几条离屏判据仍然有效")
            return ok
        }
        check(true, "当前这一页收到了 mousemove", "\(activeMoves) 次")
        for entry in entries where entry.id != selection.current {
            let moves = mouseMoves(entry.pane) ?? -1
            check(moves == 0, "藏着的 \(entry.id) 一次 mousemove 都没收到",
                  "收到了 \(moves) 次 —— 它也在为这一点算光标")
        }

        return ok
    }

    ///
    @MainActor
    private static func moveMouse(in window: NSWindow, around point: CGPoint) {
        for step in 0 ..< 12 {
            let jitter = CGFloat(step % 4) * 3
            let inWindow = CGPoint(x: point.x + jitter, y: point.y + jitter)
            let onScreenPoint = window.convertPoint(toScreen: inWindow)
            let flipped = CGPoint(
                x: onScreenPoint.x,
                y: (NSScreen.screens.first?.frame.maxY ?? 0) - onScreenPoint.y
            )
            if let event = CGEvent(
                mouseEventSource: nil, mouseType: .mouseMoved,
                mouseCursorPosition: flipped, mouseButton: .left
            ) {
                event.postToPid(ProcessInfo.processInfo.processIdentifier)
            }
            if let event = NSEvent.mouseEvent(
                with: .mouseMoved, location: inWindow, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 0, pressure: 0
            ) {
                NSApp.postEvent(event, atStart: false)
            }
            pump(0.08)
        }
        pump(0.4)
    }

    ///
    @MainActor
    private static func pump(_ seconds: TimeInterval) {
        _ = pumpUntil(seconds) { false }
    }

    @MainActor
    @discardableResult
    private static func pumpUntil(_ seconds: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            guard let event = NSApp.nextEvent(
                matching: .any, until: Date().addingTimeInterval(0.02),
                inMode: .default, dequeue: true
            ) else { continue }
            NSApp.sendEvent(event)
        }
        return condition()
    }


    @MainActor
    private static func pageWidth(_ pane: WebPane) -> Int? {
        evaluate(pane, "innerWidth").flatMap { ($0 as? NSNumber)?.intValue }
    }

    @MainActor
    private static func mouseMoves(_ pane: WebPane) -> Int? {
        evaluate(pane, "window.__moves").flatMap { ($0 as? NSNumber)?.intValue }
    }

    @MainActor
    private static func evaluate(_ pane: WebPane, _ script: String) -> Any? {
        guard let webView = pane.chromiumView else { return nil }
        var answer: Any?
        var done = false
        webView.evaluateJavaScript(script) { value, _ in
            answer = value
            done = true
        }
        _ = ProbeSupport.waitFor(timeout: 5) { done }
        return answer
    }

    @MainActor
    private static func waitForLoad(_ pane: WebPane, timeout: TimeInterval = 20) -> Bool {
        ProbeSupport.waitFor(timeout: timeout) {
            pane.chromiumView?.isLoading == false && pane.currentURL.hasSuffix("cursor.html")
        }
    }

    private static func writeProbePage() -> URL? {
        let dir = ProbeSupport.probeScratch("webcursor-probe")
        let file = dir.appendingPathComponent("cursor.html")
        let html = """
        <meta charset=utf-8><title>光标探针</title>
        <style>html,body{margin:0;height:100%}a{display:block;height:100%}</style>
        <script>
        window.__moves = 0;
        addEventListener('mousemove', function () { window.__moves++; });
        </script>
        <a href="https://example.com/">link</a>
        """
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try html.write(to: file, atomically: true, encoding: .utf8)
        } catch {
            return nil
        }
        return file
    }
}

private struct DeckEntry: Identifiable {
    let id: String
    let pane: WebPane
}

@MainActor
private final class DeckSelection: ObservableObject {
    @Published var current: String
    init(_ current: String) { self.current = current }
}

private struct DeckHarness: View {
    @ObservedObject var selection: DeckSelection
    let entries: [DeckEntry]

    var body: some View {
        ZStack {
            ForEach(entries) { entry in
                let isActive = entry.id == selection.current
                WebPaneView(pane: entry.pane, isVisible: isActive, isFocused: isActive)
                    .opacity(isActive ? 1 : 0)
                    .allowsHitTesting(isActive)
                    .zIndex(isActive ? 1 : 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
