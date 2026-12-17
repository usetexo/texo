import AppKit
import ApplicationServices

///
enum ConfirmSheetProbe {
    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 640, height: 420),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        ProbeSupport.settle(0.2)
        defer { window.orderOut(nil) }

        func ask(_ act: @escaping @MainActor (NSPanel) -> Void) -> (Bool, Bool, Bool) {
            var answer = false
            let result = respond(in: window, open: {
                answer = ConfirmSheet.ask("自检：删除这一项？", detail: "删除后不能恢复。", action: "删除", in: window)
            }, act: act)
            return (answer, result.attached, result.timedOut)
        }
        func key(_ characters: String, _ code: UInt16, in panel: NSPanel) {
            guard let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)
            else { return }
            if !panel.performKeyEquivalent(with: event) { panel.sendEvent(event) }
        }

        let (returned, attached, returnTimedOut) = ask { key("\r", 36, in: $0) }
        check(!returned && !returnTimedOut, "确认框里按回车 = 取消（不会一回车就删）", "answer=\(returned) timedOut=\(returnTimedOut)")
        check(attached, "确认框挂在发起它的窗口上（sheet）")
        let (escaped, _, escapeTimedOut) = ask { key("\u{1b}", 53, in: $0) }
        check(!escaped && !escapeTimedOut, "确认框里按 Esc = 取消", "answer=\(escaped) timedOut=\(escapeTimedOut)")
        var pressed = false
        let (confirmed, _, _) = ask { pressed = pressButton("confirm-sheet-action", in: $0) }
        check(pressed && confirmed, "点危险那颗才算同意", "pressed=\(pressed) answer=\(confirmed)")
        return ok
    }

    // Both swift test and the pre-window TEXO_PROBE entry point can run before
    // AppKit registers the application's accessibility service.
    @MainActor
    private static let prepareAccessibility: Void = {
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()),
                                         kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
    }()

    @MainActor
    static func pressButton(_ identifier: String, in window: NSWindow) -> Bool {
        _ = prepareAccessibility
        guard let content = window.contentView else { return false }
        // A self-query initializes the semantic tree even without an external AX client.
        // SwiftUI can draw a button without creating an NSButton subview.
        var windows: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()),
                                          kAXWindowsAttribute as CFString, &windows)
        func press(in element: AnyObject) -> Bool {
            if element.accessibilityIdentifier?() == identifier {
                return element.accessibilityPerformPress?() == true
            }
            guard let children = element.accessibilityChildren?() ?? nil else { return false }
            return children.contains { press(in: $0 as AnyObject) }
        }
        return press(in: content)
    }

    /// Drive the active sheet while its synchronous modal loop is running.
    @MainActor
    static func respond(in window: NSWindow, open: () -> Void, act: @escaping @MainActor (NSPanel) -> Void)
        -> (attached: Bool, timedOut: Bool) {
        _ = prepareAccessibility
        var attached = false
        var timedOut = false
        let timer = Timer(timeInterval: 0.4, repeats: false) { _ in
            MainActor.assumeIsolated {
                guard let panel = ConfirmSheet.current else { NSApp.stopModal(withCode: .abort); return }
                attached = window.attachedSheet === panel
                act(panel)
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        let guardTimer = Timer(timeInterval: 3, repeats: false) { _ in
            MainActor.assumeIsolated {
                timedOut = true
                NSApp.stopModal(withCode: .abort)
            }
        }
        RunLoop.main.add(guardTimer, forMode: .modalPanel)
        defer { guardTimer.invalidate() }
        open()
        return (attached, timedOut)
    }
}
