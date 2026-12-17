import AppKit
import Testing
@testable import TexoApp

@MainActor
@Suite(.serialized, AppKitTestScope())
struct WindowButtonsTests {
    private static func makeWindow(width: CGFloat = 900, height: CGFloat = 600) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: -12_000, y: -12_000, width: width, height: height),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        window.layoutIfNeeded()
        return window
    }

    private static func buttonRectsInWindow(_ window: NSWindow) -> [NSRect] {
        WindowButtons.buttonTypes.compactMap { kind in
            guard let button = window.standardWindowButton(kind),
                  let host = button.superview
            else { return nil }
            return host.convert(button.frame, to: nil)
        }
    }

    private static func waitUntil(timeout: Duration = .seconds(2), _ condition: () -> Bool) async throws -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while clock.now < deadline {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(15))
        }
        return condition()
    }

    private static func expectAligned(
        in window: NSWindow,
        expectedCenterFromTop: CGFloat,
        expectedXs: [CGFloat],
        expectBottomHit: Bool = true
    ) throws {
        let rects = buttonRectsInWindow(window)
        #expect(rects.count == WindowButtons.buttonTypes.count)
        let windowHeight = window.frame.height
        for (index, rect) in rects.enumerated() {
            let centerFromTop = windowHeight - rect.midY
            #expect(abs(centerFromTop - expectedCenterFromTop) <= 0.5,
                    "button \(index) centerFromTop=\(centerFromTop), expected=\(expectedCenterFromTop)")
            #expect(abs(rect.origin.x - expectedXs[index]) <= 0.5,
                    "button \(index) x=\(rect.origin.x), expected=\(expectedXs[index])")
        }
        if expectBottomHit,
           let closeButton = window.standardWindowButton(.closeButton),
           let theme = window.contentView?.superview,
           let closeRect = rects.first
        {
            let hit = theme.hitTest(NSPoint(x: closeRect.midX, y: closeRect.minY + 1))
            #expect(hit === closeButton)
        }
    }

    @Test("默认外壳保持原生按钮间距、居中对齐并扩展标题栏命中区")
    func defaultShellPreservesNativePitchCentersAndHitTestsBottomEdge() async throws {
        let window = Self.makeWindow()
        let controller = WindowButtonAlignmentController()
        defer {
            controller.detach()
            window.close()
            window.contentView = nil
        }

        let naturalXs = WindowButtons.baselineX(for: window)
        #expect(naturalXs.count == 3)
        let expectedXs = naturalXs.map { $0 + MacShell.inset }
        let expectedCenter = AppTheme.topBarHeight / 2 + MacShell.inset

        controller.attach(to: window)
        try await Task.sleep(for: .milliseconds(40))

        try Self.expectAligned(
            in: window,
            expectedCenterFromTop: expectedCenter,
            expectedXs: expectedXs,
            expectBottomHit: true
        )
    }

    @Test("零内边距对齐时只居中不横向偏移且不改动标题栏容器高度")
    func zeroInsetAlignsVerticallyWithoutShiftingXOrContainerHeight() async throws {
        let window = Self.makeWindow()
        let initialContainerHeight = try #require(WindowButtons.titlebarContainer(for: window)?.frame.height)
        let naturalXs = WindowButtons.baselineX(for: window)
        let controller = WindowButtonAlignmentController(inset: 0)
        defer {
            controller.detach()
            window.close()
            window.contentView = nil
        }

        controller.attach(to: window)
        try await Task.sleep(for: .milliseconds(40))

        try Self.expectAligned(
            in: window,
            expectedCenterFromTop: AppTheme.topBarHeight / 2,
            expectedXs: naturalXs,
            expectBottomHit: true
        )
        let afterContainerHeight = try #require(WindowButtons.titlebarContainer(for: window)?.frame.height)
        #expect(abs(afterContainerHeight - initialContainerHeight) <= 0.5)
    }

    @Test("修改 window.title 保持三颗灯对齐并将连续变更合并为单轮重排")
    func titleMutationsStayAlignedAndCoalesceBursts() async throws {
        let window = Self.makeWindow()
        let controller = WindowButtonAlignmentController()
        defer {
            controller.detach()
            window.close()
            window.contentView = nil
        }

        let naturalXs = WindowButtons.baselineX(for: window)
        let expectedXs = naturalXs.map { $0 + MacShell.inset }
        let expectedCenter = AppTheme.topBarHeight / 2 + MacShell.inset

        controller.attach(to: window)
        try await Task.sleep(for: .milliseconds(40))
        try Self.expectAligned(in: window, expectedCenterFromTop: expectedCenter, expectedXs: expectedXs)

        window.title = "Workspace Alpha"
        try await Task.sleep(for: .milliseconds(40))
        try Self.expectAligned(in: window, expectedCenterFromTop: expectedCenter, expectedXs: expectedXs)

        let beforeBurst = controller.alignPassCount
        for index in 1...10 {
            window.title = "Workspace Burst \(index)"
        }
        let settled = try await Self.waitUntil {
            controller.alignPassCount > beforeBurst
        }
        #expect(settled)
        try await Task.sleep(for: .milliseconds(40))
        #expect(controller.alignPassCount - beforeBurst == 1)
        try Self.expectAligned(in: window, expectedCenterFromTop: expectedCenter, expectedXs: expectedXs)

        // Verify zero-inset mode also stays aligned across title changes.
        controller.detach()
        let zeroController = WindowButtonAlignmentController(inset: 0)
        defer { zeroController.detach() }
        zeroController.attach(to: window)
        try await Task.sleep(for: .milliseconds(40))
        window.title = "Workspace Beta"
        try await Task.sleep(for: .milliseconds(40))
        try Self.expectAligned(
            in: window,
            expectedCenterFromTop: AppTheme.topBarHeight / 2,
            expectedXs: naturalXs
        )
    }

    @Test("副标题、文档编辑态、连续缩放保持对齐且空闲零重排")
    func subtitleDocumentEditedAndResizesStayAlignedWithZeroIdleChurn() async throws {
        let window = Self.makeWindow()
        let controller = WindowButtonAlignmentController()
        defer {
            controller.detach()
            window.close()
            window.contentView = nil
        }

        let naturalXs = WindowButtons.baselineX(for: window)
        let expectedXs = naturalXs.map { $0 + MacShell.inset }
        let expectedCenter = AppTheme.topBarHeight / 2 + MacShell.inset

        controller.attach(to: window)
        try await Task.sleep(for: .milliseconds(40))

        window.subtitle = "Detail Subtitle"
        try await Task.sleep(for: .milliseconds(40))
        try Self.expectAligned(in: window, expectedCenterFromTop: expectedCenter, expectedXs: expectedXs)

        window.isDocumentEdited = true
        try await Task.sleep(for: .milliseconds(40))
        try Self.expectAligned(in: window, expectedCenterFromTop: expectedCenter, expectedXs: expectedXs)

        window.isDocumentEdited = false
        try await Task.sleep(for: .milliseconds(40))
        try Self.expectAligned(in: window, expectedCenterFromTop: expectedCenter, expectedXs: expectedXs)

        for size in [NSSize(width: 980, height: 680), NSSize(width: 1280, height: 820), NSSize(width: 720, height: 500)] {
            window.setFrame(NSRect(x: -12_000, y: -12_000, width: size.width, height: size.height), display: true)
            try await Task.sleep(for: .milliseconds(40))
            try Self.expectAligned(in: window, expectedCenterFromTop: expectedCenter, expectedXs: expectedXs)
        }

        let beforeIdle = controller.alignPassCount
        try await Task.sleep(for: .milliseconds(120))
        #expect(controller.alignPassCount == beforeIdle)
    }

    @Test("全屏过渡期间暂停重摆，退出全屏或未进全屏恢复 key 时重新对齐")
    func fullscreenTransitionSuppressionAndRecovery() async throws {
        let window = Self.makeWindow()
        let controller = WindowButtonAlignmentController()
        defer {
            controller.detach()
            window.close()
            window.contentView = nil
        }

        let naturalXs = WindowButtons.baselineX(for: window)
        let expectedXs = naturalXs.map { $0 + MacShell.inset }
        let expectedCenter = AppTheme.topBarHeight / 2 + MacShell.inset

        controller.attach(to: window)
        try await Task.sleep(for: .milliseconds(40))
        try Self.expectAligned(in: window, expectedCenterFromTop: expectedCenter, expectedXs: expectedXs)

        // Entering fullscreen suppresses alignment even when AppKit resets button positions.
        NotificationCenter.default.post(name: NSWindow.willEnterFullScreenNotification, object: window)
        let passesAtFullScreenStart = controller.alignPassCount
        window.title = "Transitioning To Fullscreen"
        try await Task.sleep(for: .milliseconds(40))
        #expect(controller.alignPassCount == passesAtFullScreenStart)
        let closeDuringTransition = try #require(window.standardWindowButton(.closeButton))
        let closeTopDuringTransition = window.frame.height - (closeDuringTransition.superview?.convert(closeDuringTransition.frame, to: nil).midY ?? 0)
        #expect(abs(closeTopDuringTransition - expectedCenter) > 1.0)

        // If fullscreen transition failed and the window became key again while not fullscreen, recovery clears suppression.
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        try await Task.sleep(for: .milliseconds(40))
        try Self.expectAligned(in: window, expectedCenterFromTop: expectedCenter, expectedXs: expectedXs)

        // Normal fullscreen cycle: willEnter -> didEnter -> willExit -> didExit restores alignment.
        NotificationCenter.default.post(name: NSWindow.willEnterFullScreenNotification, object: window)
        NotificationCenter.default.post(name: NSWindow.didEnterFullScreenNotification, object: window)
        NotificationCenter.default.post(name: NSWindow.willExitFullScreenNotification, object: window)
        window.title = "Exiting Fullscreen"
        try await Task.sleep(for: .milliseconds(30))
        NotificationCenter.default.post(name: NSWindow.didExitFullScreenNotification, object: window)
        try await Task.sleep(for: .milliseconds(40))
        try Self.expectAligned(in: window, expectedCenterFromTop: expectedCenter, expectedXs: expectedXs)
    }

    @Test("重复对齐幂等且关闭或分离后无循环引用泄漏")
    func idempotentAlignAndCleanTeardownWithoutRetainCycle() async throws {
        let window = Self.makeWindow()
        defer {
            window.close()
            window.contentView = nil
        }

        let naturalXs = WindowButtons.baselineX(for: window)
        let expectedXs = naturalXs.map { $0 + MacShell.inset }
        let expectedCenter = AppTheme.topBarHeight / 2 + MacShell.inset

        for _ in 0..<5 {
            WindowButtons.align(in: window)
        }
        try Self.expectAligned(in: window, expectedCenterFromTop: expectedCenter, expectedXs: expectedXs)

        weak var weakController: WindowButtonAlignmentController?
        do {
            let controller = WindowButtonAlignmentController()
            weakController = controller
            controller.attach(to: window)
            try await Task.sleep(for: .milliseconds(30))
            window.close()
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(weakController == nil)
    }
}
